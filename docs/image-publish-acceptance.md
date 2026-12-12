# GCE image publication acceptance

This is a plan for an authorised live run. The offline suite uses doubles
and a scripted localhost HTTP server. Neither proves that Google will accept
the request, that the image is private or that a guest will boot.

## Before the run

- Use an isolated, billable test project, a private image project, a single
  zone and an approved identity. Record driver, Core and Compute gem revisions.
  Prefer Core with the verification and lifecycle protections in
  [Core #2219](https://github.com/test-kitchen/test-kitchen/pull/2219).
- Check the normal VM permissions and the additional permissions for
  [custom image creation](https://docs.cloud.google.com/compute/docs/images/create-custom),
  including `compute.instances.get`, `compute.disks.get` and
  `compute.disks.useReadOnly` on the source side. Check `compute.images.create`,
  `compute.images.setLabels`, `compute.images.get` and
  [`compute.globalOperations.get`](https://docs.cloud.google.com/compute/docs/reference/rest/v1/globalOperations/get)
  in the destination. The consumer needs `compute.images.useReadOnly`.
  Confirm that the operator can inspect access and remove the test image.
  Review inherited roles and public access before capturing any data.
- Reuse the Ubuntu, SSH transport and metadata setup from the proposed
  [integration suite in #174](https://github.com/test-kitchen/kitchen-google/pull/174).
  Check the project's OS Login policy. Use only the Linux suite. Omit the
  Windows firewall steps. Use a separate manual run with serial execution
  and cleanup on failure, outside the default test task.
- Make separate builder and consumer Kitchen roots. Pick a unique run ID and
  image name, for example `tested-20261212-01`. Confirm the name is unused.
  Record the starting inventory. Keep the builder's original source project
  and image name separate from the output coordinates.

## Capture and boot

1. Configure [the builder](../README.md#publishing-a-linux-image) with
   `prepared_linux: false`. Have the shell provisioner write a non-secret
   run ID to `/etc/kitchen-image-build`. Add a real verifier that checks the
   exact marker and the installed software. PR #174's provisioner assertions
   alone do not establish that the consumer inherited anything.
2. Run `bundle exec kitchen verify default-ubuntu-2204`. Record the VM and boot
   disk names, numeric IDs, zone, disk size and attachment. Confirm there is
   just one persistent disk. An unprepared publish must fail without an insert.
3. Prepare and shut down the guest as described in the README. Confirm
   `TERMINATED`, disk `READY` and no other disk users. Set `prepared_linux: true`.
   Run `bundle exec kitchen publish default-ubuntu-2204`.
4. Record the [insert](https://docs.cloud.google.com/compute/docs/reference/rest/v1/images/insert)
   request UUID, global operation name, terminal status and errors. Check the
   [image](https://docs.cloud.google.com/compute/docs/reference/rest/v1/images)
   is `READY` with the expected source disk URL, `sourceDiskId`, request label,
   numeric image ID and no family. Compare effective access with the intended
   private audience. Check that the source is still stopped and unchanged.
5. Repeat publish and confirm the same image ID and a single successful
   creation. In the consumer root use exactly the reported `image_project`
   and `image_name`. Omit provisioning that could create the marker.
   Run `bundle exec kitchen create default-ubuntu-2204` and
   `bundle exec kitchen verify default-ubuntu-2204`. Confirm a different VM
   ID, the new disk's `sourceImageId` matches the published image ID, SSH works,
   the exact marker survived, and machine identity was regenerated.

## Recovery and cleanup

- On separate disposable builds, try a pre-existing destination and an
  identity without insert permission. Confirm the existing image ID and
  access are unchanged. Do not change IAM to simulate a denial.
- On another build, interrupt after insert acceptance. Keep the local
  checkpoints. Retry publication and confirm reconciliation of the original
  request and operation without a second image. For a missing operation,
  verify the labelled result and source ID before accepting success.
- On a separate disposable build interrupt polling and request destroy
  while the operation is still running. Confirm the source survives and
  Core refuses another publish. Once the original image is ready, retry
  destroy. Verify that the first observed target ID matches the surviving
  image and that recovery issued only reads against the image and global
  operation. Confirm the original VM was removed exactly once.
- In a cleanup step that runs even after failure, reconcile uncertain
  operations first. In each root run `bundle exec kitchen destroy default-ubuntu-2204`
  only for the recorded source or consumer. Confirm the published image
  survives. Remove only this run's test image after matching its project,
  name, ID and request label. Check for retained disks and compare against
  the initial inventory. Report unresolved resources with their IDs and cost
  owner. Retain redacted evidence only.
