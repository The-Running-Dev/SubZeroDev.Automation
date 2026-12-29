# Run Acceptance in GitHub Actions

[Back to the README](../README.md)

The [reusable workflow](../.github/workflows/hyperv-acceptance.yml) runs an app scenario on a dedicated Windows runner attached to the Hyper-V host. It checks out the app and shared runner, stages an optional package artifact from the same workflow run, and uploads evidence after success or failure.

## Configure the Host and Caller

1. Prepare and [qualify a disposable VM](setup.md#qualify-a-fixture). Use a separate VM from any existing manual run.
2. Register a Windows self-hosted runner with the label `windows-hyperv` or supply your own `runner_label`. Its account must be able to run the Hyper-V operations from an elevated PowerShell 7.6+ process. Limit the runner or runner group to the app repositories and workflows you trust. [GitHub self-hosted runner security](https://docs.github.com/en/actions/reference/security/secure-use)
3. Configure `GUEST_ADMIN_USER` and `GUEST_ADMIN_PASSWORD` as caller repository secrets. Add `GUEST_STANDARD_USER` and `GUEST_STANDARD_PASSWORD` together for any scenario with a standard-user step. Use guest-local credentials for this disposable fixture.
4. Use a manually dispatched caller workflow on a protected ref. The reusable job requires that event and ref protection before it requests the self-hosted runner. Start with one disposable VM per app job. The runner rejects simultaneous operations against the same VM.

## Call the Workflow

The caller still builds and signs its own installers. With `input_artifact` supplied, upload package files from an earlier job in the same run. Paths from that artifact are extracted to the caller checkout's `artifacts/` folder. For example, an artifact containing `candidate.msi` satisfies a root scenario with `"candidate": "artifacts/candidate.msi"`.

Add a job like this after the app's package build. This fragment assumes a caller job named `build` that uploads the `windows-packages` artifact.

```yaml
jobs:
  vm_acceptance:
    needs: build
    uses: The-Running-Dev/SubZeroDev.Automation/.github/workflows/hyperv-acceptance.yml@main
    with:
      vm_name: MyAppFixture
      scenario_path: windows-vm.json
      input_artifact: windows-packages
    secrets:
      GUEST_ADMIN_USER: ${{ secrets.GUEST_ADMIN_USER }}
      GUEST_ADMIN_PASSWORD: ${{ secrets.GUEST_ADMIN_PASSWORD }}
      GUEST_STANDARD_USER: ${{ secrets.GUEST_STANDARD_USER }}
      GUEST_STANDARD_PASSWORD: ${{ secrets.GUEST_STANDARD_PASSWORD }}
```

| Input | Default or requirement |
|---|---|
| `vm_name` | Required. Exact disposable VM name |
| `runner_label` | `windows-hyperv` |
| `runner_ref` | `main`. Branch, tag or commit to check out for the PowerShell runner |
| `checkpoint` | `clean` |
| `scenario_path` | `windows-vm.json` relative to the app checkout |
| `input_artifact` | Optional. Package artifact from an earlier job in the same workflow |

Pin the reusable workflow reference and `runner_ref` to the same tested commit when you need repeatability. `main` is suitable for iterating on the shared runner. [GitHub reusable workflow syntax](https://docs.github.com/en/actions/how-tos/reuse-automations/reuse-workflows)

The job summary shows the run verdict, the failure phase, and the failed step when available. Download the `vm-evidence-...` artifact for the collected archive and manifest. Input packages stay out of that artifact. The evidence can include screenshots, account names, the VM name and process command lines. The workflow keeps the artifact for 90 days, and on a public repository other signed-in GitHub users can download it.
