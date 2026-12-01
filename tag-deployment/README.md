# kusari-ingest/tag-deployment Action

Tags a deployment in the [Kusari Platform](https://www.kusari.dev/). After a deploy, it tags the deployed image SBOM version with `environment=<value>`, finds the source SBOM version deployed with it (the source SBOM in the same component as the image SBOM), and tags that too. Earlier versions of both SBOMs lose the tag, so it always marks what is deployed now.

It installs the kusari CLI, logs in, and runs `kusari platform sboms tag-deployment`.

## Tagging a deployment

The build job uploads the image SBOM with the root `kusaridev/kusari-ingest` action and exposes its `sbom-id` and `sbom-version-id` outputs as job outputs. Those outputs are set only when `results-file` or `map-components` is set, and hold the first ingested SBOM's IDs. The deploy job passes them to this action after it deploys.

```yaml
jobs:
  build:
    runs-on: ubuntu-latest
    outputs:
      sbom-id: ${{ steps.ingest.outputs.sbom-id }}
      sbom-version-id: ${{ steps.ingest.outputs.sbom-version-id }}
    steps:
      - uses: actions/checkout@v4

      - uses: [Your image build and push steps]

      - uses: kusaridev/kusari-ingest@v4
        id: ingest
        with:
          generate: true
          image: 'ghcr.io/myorg/myapp:${{ github.sha }}'
          results-file: kusari-results.json
          tenant-endpoint: 'https://[kusari-tenant-id].api.us.kusari.cloud'
          client-id: ${{ secrets.KUSARI_CLIENT_ID }}
          client-secret: ${{ secrets.KUSARI_CLIENT_SECRET }}

  deploy:
    needs: build
    runs-on: ubuntu-latest
    permissions:
      contents: read   # for the commit time lookup
    steps:
      - uses: [Your deploy steps]

      - uses: kusaridev/kusari-ingest/tag-deployment@v4
        with:
          sbom-id: ${{ needs.build.outputs.sbom-id }}
          sbom-version-id: ${{ needs.build.outputs.sbom-version-id }}
          value: prod
          tenant-endpoint: 'https://[kusari-tenant-id].api.us.kusari.cloud'
          client-id: ${{ secrets.KUSARI_CLIENT_ID }}
          client-secret: ${{ secrets.KUSARI_CLIENT_SECRET }}
```

This tags both versions `environment=prod`. To record another kind of deployment, set `label`: `label: region` with `value: eu-west` tags `region=eu-west` and leaves the `environment` tags as they are.

### Tagging by commit SHA

A deploy pipeline that has the commit SHA but not the SBOM IDs, such as a separate promotion pipeline, passes `commit-sha` instead of `sbom-id` and `sbom-version-id`. The action tags the newest image SBOM version uploaded with that commit; hidden SBOMs and other SBOM types are skipped.

`commit-sha` must be the full SHA the build passed to the root action's `commit-sha` input, which is `github.sha` by default. The lookup is exact, so a short SHA never matches. If the commit built several images, `name` picks one: its full name, or the end of it after a `/` (`acme/api` matches `ghcr.io/acme/api`). When it is needed and missing, or matches none, the "Deployment tag failed" annotation lists the image SBOMs at the commit.

```yaml
on:
  workflow_dispatch:
    inputs:
      commit-sha:
        description: 'Full SHA of the build commit to promote'
        required: true

jobs:
  promote:
    runs-on: ubuntu-latest
    permissions:
      contents: read   # for the commit time lookup
    steps:
      - uses: [Your deploy steps, which know the commit SHA being promoted]

      - uses: kusaridev/kusari-ingest/tag-deployment@v4
        with:
          commit-sha: ${{ inputs.commit-sha }}   # the full SHA the build uploaded with
          name: acme/api                          # only when the commit built several images
          value: prod
          tenant-endpoint: 'https://[kusari-tenant-id].api.us.kusari.cloud'
          client-id: ${{ secrets.KUSARI_CLIENT_ID }}
          client-secret: ${{ secrets.KUSARI_CLIENT_SECRET }}
```

Pass either `commit-sha` or both IDs. Passing both forms, or `name` without `commit-sha`, is a failed tag and the CLI is not run.

### Failures warn by default

Tagging runs after the deploy, so by default a failed tag does not fail the job. When tagging fails (bad credentials, the API is down, the CLI could not be installed, an empty `sbom-id` or `sbom-version-id`, no image SBOM at `commit-sha`), the run shows a "Deployment tag failed" warning with the CLI's error, and the step passes. The annotation shows on every run until the cause is fixed. Set `fail-on-error: true` to fail the step instead.

If the source SBOM has no version to tag, the image version is still tagged, and the run shows a "Source SBOM not tagged" warning and adds the same line to the step summary. The step passes.

### Commit time

The CLI uses the deployed commit's committer date to pick the source SBOM version when none matches the image version's commit. When `commit-time` is empty, the action looks up the committer date of `commit-sha` (or `github.sha` when `commit-sha` is empty) in `github.repository` through the GitHub API with `github-token`. The token needs `contents: read`. If the lookup fails, it tags without a commit time, and the CLI picks the source version by the image version's upload time instead. The lookup never fails the step. The run shows a "Commit time not found" warning only when the source version was picked by time; when the source SBOM has a version at the image's commit, the commit time is not used and there is no warning.

Pass `commit-time` when the deploy runs in a different repo than the build. With `commit-sha`, the lookup fails there, since the commit is not in the deploy's repo. Without `commit-sha`, it would find the deploy commit's time and could pick the wrong source SBOM version; the same goes for a deploy at a different commit than the build.

### API key permissions

When using an [API key](https://docs.us.kusari.cloud/administration/api-keys), it needs `platform_data_read` (to find the source SBOM version) and `platform_data_write` (to move the tags). See [available permissions](https://docs.us.kusari.cloud/administration/api-keys#available-permissions).

## Inputs

### `sbom-id`

**Required** unless `commit-sha` is set - Kusari Platform SBOM ID of the deployed image SBOM: the root action's `sbom-id` output. Default: `""`

### `sbom-version-id`

**Required** unless `commit-sha` is set - Kusari Platform version ID of the deployed image SBOM version: the root action's `sbom-version-id` output. Default: `""`

### `commit-sha`

**Optional** - Full commit SHA the image SBOM was uploaded with: the root action's `commit-sha` input, `github.sha` by default. Tags the newest image SBOM version uploaded with that commit, instead of taking `sbom-id` and `sbom-version-id`. There is no default; see [Tagging by commit SHA](#tagging-by-commit-sha). Default: `""`

### `name`

**Optional** - With `commit-sha`, the image SBOM to tag when the commit built several: its full name, or the end of it after a `/`, case-insensitive. Default: `""`

### `value`

**Required** - Where the version is deployed, such as `prod`. Tagged as `<label>=<value>`.

### `label`

**Optional** - Tag label. Default: `environment`

### `commit-time`

**Optional** - Committer date of the deployed commit, RFC3339 (e.g. `2026-10-01T12:00:00Z`). Passed as is when set. When empty, it is looked up for `commit-sha`, or `github.sha` when `commit-sha` is empty; see [Commit time](#commit-time). A failed lookup warns only when the source SBOM version was picked by time. Default: `""`

### `github-token`

**Optional** - Token for the commit time lookup. Needs `contents: read`. Default: `${{ github.token }}`

### `tenant-endpoint`

**Required** - Kusari Platform tenant api endpoint

### `client-id`

**Required** - Client id for auth token provider

### `client-secret`

**Required** - Client secret for auth token provider

### `token-endpoint`

**Required** - Kusari Platform auth token provider endpoint. Default: `https://auth.us.kusari.cloud/oauth2/token`

### `fail-on-error`

**Optional** - When `true`, a failed tag fails the step. Otherwise it is a warning and the step passes. See [Failures warn by default](#failures-warn-by-default). Default: `false`

## Outputs

### `result`

The JSON the CLI printed: the `label`, the `value`, and for the `image` and `source` SBOMs the version tagged (and with `commit-sha`, the image SBOM's `name`), whether the tag was `created`, `already_tagged` or `not_tagged`, and the versions the tag was ended on. When a step failed, the parts it did not finish are left out.
