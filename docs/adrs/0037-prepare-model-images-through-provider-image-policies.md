# 0037: Prepare model images through provider image policies

## Status

Moved to [droids ADR 0011](https://github.com/akonwi/droids/blob/main/docs/adrs/0011-prepare-model-images-through-provider-image-policies.md) with the runtime
([ADR 0104](./0104-consume-droids-as-an-external-module.md)). The text
as accepted here is at [0037 in Kit commit f2ea6aa8](https://github.com/akonwi/kit/blob/f2ea6aa85281a2b3958f581cce95417329abd790/docs/adrs/0037-prepare-model-images-through-provider-image-policies.md).

## Kit

Kit asks the active model's image policy whether a session accepts image
attachments, whether `inspect_image` and other image-producing tools are
enabled, and what image input capability to report to clients. Kit's
attachment upload and `inspect_image` apply droids' provider-neutral
model-image limits. When a provider rejects a prepared request, Kit shows the
provider's bounded reason on the failed turn alongside its own description of
the failure, and the session stays usable.
