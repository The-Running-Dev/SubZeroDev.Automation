import { defineLandingPage } from "subzerodev-platform-ui-landing-page";

const repository = "https://github.com/The-Running-Dev/SubZeroDev.Automation";
const runners = "https://github.com/The-Running-Dev/SubZeroDev.Runners";

const body = `
<header class="bar">
  <span class="mark"><img src="/mark.svg" width="28" height="28" alt="">SubZeroDev.Automation</span>
  <nav>
    <a href="/docs/setup/">Docs</a>
    <a href="#runners">Runners</a>
    <a href="#status">Status</a>
    <a href="${repository}">GitHub</a>
  </nav>
</header>
<main>
  <section class="hero">
    <div>
      <p class="eyebrow">No release and no licence file yet</p>
      <h1>Test a Windows installer on a machine you can reset</h1>
      <p class="lead">PowerShell scripts that restore a disposable Hyper-V VM to a checkpoint, then install, launch,
      upgrade or uninstall your app under the accounts you choose. They answer the elevation prompts you told them to
      expect and collect logs, screenshots and a verdict.</p>
      <p class="actions">
        <a class="button" href="/docs/setup/">Quick start</a>
        <a href="${repository}">Read the source</a>
      </p>
    </div>
    <figure>
      <pre><code>{
  <b>"SchemaVersion"</b>: 1,
  <b>"Name"</b>: "Install and uninstall",
  <b>"Packages"</b>: { "candidate": "artifacts/candidate.msi" },
  <b>"Steps"</b>: [
    { "Id": "install", "Account": "Standard",
      "Action": "InstallMsi", "Integrity": "Elevated",
      "Package": "candidate",
      "PromptAnswers": ["Credential"] },
    { "Id": "remove", "Account": "Administrator",
      "Action": "UninstallMsi", "Integrity": "Elevated",
      "Package": "candidate" },
    { "Id": "gone", "Account": "Standard",
      "Action": "AssertMsi", "Package": "candidate",
      "Context": "Absent" }
  ]
}</code></pre>
      <figcaption>An example scenario for a made-up app: install from a standard account with the administrator's
      credential, uninstall, and check that nothing is left registered.</figcaption>
    </figure>
  </section>

  <section>
    <h2>What a build server does not tell you</h2>
    <div class="columns">
      <div>
        <h3>Does it install on a clean machine?</h3>
        <p>A developer PC or a reused build agent already has runtimes, settings and earlier versions on it. Each run
        here starts from the same checkpoint.</p>
      </div>
      <div>
        <h3>What does a standard user see?</h3>
        <p>Silent installs as an administrator skip the elevation prompts your users get. The fixture has two accounts
        and keeps the default Windows prompts.</p>
      </div>
      <div>
        <h3>What actually happened?</h3>
        <p>A green tick is not much to go on. A run leaves a manifest, logs and screenshots behind, and names the step
        that failed.</p>
      </div>
    </div>
  </section>

  <section>
    <h2>How a run works</h2>
    <ol class="steps">
      <li><h3>Validate the scenario</h3><p>A JSON or PowerShell data file is checked before any VM is touched.</p></li>
      <li><h3>Restore the checkpoint</h3><p>The named VM goes back to its saved state and starts.</p></li>
      <li><h3>Stage the inputs</h3><p>Packages and hook scripts are copied into the guest and hashed.</p></li>
      <li><h3>Run the steps</h3><p>Each step runs as the administrator or the standard user, limited or elevated:
      install or uninstall an MSI, run a package, apply an update, check an MSI or machine state, or run your own
      script. Expected prompts are answered, unexpected ones are cancelled, and the run stops at the first failed
      step.</p></li>
      <li><h3>Collect the evidence</h3><p><code>run.json</code>, screenshots, logs and a ZIP archive are written on the
      host. See <a href="/docs/results/">results</a>.</p></li>
    </ol>
  </section>

  <section>
    <h2>Read this before you run it</h2>
    <div class="warnings">
      <ul>
        <li><strong>A run erases work in the VM.</strong> It restores the checkpoint without asking again;
        <code>-DisposableVm</code> is the only acknowledgement. Everything written in that VM since the checkpoint is
        lost. Check the VM name, including the one in <code>vm.defaults.json</code>, and never point it at a VM you
        care about.</li>
        <li><strong>The upgrade helper has no such switch.</strong> <code>upgrades/Invoke-UpgradeRun.ps1</code> turns
        its VM off hard and restores it, and its default VM name and folders are the author's. Pass your own.</li>
        <li><strong>Use throwaway guest passwords.</strong> The runner briefly writes a password to the guest registry
        for automatic sign-in and then removes it. The fixture builder's answer file holds both passwords in plain text
        until cleanup. After an interrupted run, check the guest.</li>
        <li><strong>Evidence can hold private data.</strong> Screenshots, account names, the VM name and process command
        lines can all be in it. The <a href="/docs/ci/">CI workflow</a> uploads it as a build artifact kept for 90
        days; on a public repository, other signed-in GitHub users can download it.</li>
        <li><strong>The host side is elevated.</strong> A runner that drives Hyper-V can do anything on that machine.
        Give it only repositories and workflows you trust, never pull requests from forks.</li>
        <li><strong>Release and secret helpers overwrite.</strong> Publishing a tree replaces the whole target branch,
        the secret scripts replace existing GitHub secrets without asking, and release keys are stored unencrypted on
        your disk. Read the script's documentation first.</li>
      </ul>
    </div>
  </section>

  <section>
    <h2>How to start</h2>
    <p class="intro">You need a Windows host with Hyper-V, PowerShell 7.6 or later run as administrator, and a
    disposable Windows 11 VM with a local administrator, a standard user, the default UAC settings and an offline
    checkpoint called <code>clean</code>. You can <a href="/docs/setup/">prepare one by hand or build it from an en-US
    Windows 11 ISO</a>. Searching the Start menu to launch an app relies on English Windows.</p>
    <pre><code><i># check a scenario; this reads files only</i>
<b>git clone</b> ${repository}.git
<b>Set-Location</b> SubZeroDev.Automation
<b>pwsh</b> -NoProfile -File ./Invoke-VmScenario.ps1 -ScenarioPath ./examples/windows-vm.json -ValidateOnly

<i># run it: restores the checkpoint of the VM you name</i>
<b>$admin</b> = Get-Credential -UserName TestAdmin
<b>$standard</b> = Get-Credential -UserName TestUser
<b>./Invoke-VmScenario.ps1</b> -ScenarioPath ./examples/windows-vm.json -VMName AppTest &#96;
    -AdminCredential $admin -StandardCredential $standard -DisposableVm</code></pre>
    <p>Then write your own with <a href="/docs/scenarios/">scenarios</a> and <a href="/docs/parameters/">parameters</a>,
    and <a href="/docs/ci/">run it from GitHub Actions</a>.</p>
  </section>

  <section>
    <h2>Also in the repository</h2>
    <ul class="edges">
      <li><a href="/docs/release-packages/">Package</a> a Windows app with Velopack and publish the release, with
      <a href="/docs/release-keys/">signing keys and GitHub Apps</a> set up by script.</li>
      <li>Run one batch of commands in an elevated <a href="/docs/admin-session/">admin session</a>.</li>
      <li>Set up <a href="/docs/app-deploy/">deployment</a>, <a href="/docs/repository-secrets/">repository secrets</a>
      and <a href="/docs/settings-deploy/">settings</a>. These are built around the author's own infrastructure; read
      them before you borrow them.</li>
    </ul>
  </section>

  <section id="runners">
    <h2>SubZeroDev.Runners: self-hosted runners on one PC</h2>
    <p class="intro">A companion repository that runs GitHub Actions jobs on your own Windows PC with Docker Desktop.
    GitHub keeps the triggers, logs, checks, secrets and artifacts; the jobs execute on your machine, with no inbound
    ports.</p>
    <div class="columns">
      <div>
        <h3>Windows</h3>
        <p>A native runner process under your signed-in, non-elevated account. Nothing is installed as a service or a
        scheduled task. An optional Startup entry starts it when you sign in.</p>
      </div>
      <div>
        <h3>Linux</h3>
        <p>A runner in a Docker container with the build tools already in the image. One Windows job and one Linux job
        can run side by side, and more slots can be added.</p>
      </div>
      <div>
        <h3>Operation</h3>
        <p>A host manager plans, adds, holds, updates and retires runners, and lets a running job finish before it stops
        one.</p>
      </div>
    </div>
    <p>These runners are not elevated, so they are not the Hyper-V runner that the acceptance workflow needs.</p>
    <div class="warnings">
      <ul>
        <li><strong>A job is code running on your PC.</strong> A Windows job can reach everything your account can. A
        Linux job gets a privileged Docker daemon and can take over the Docker Desktop VM, including Windows drives
        shared with it.</li>
        <li><strong>Private repositories only.</strong> Do not register these to a public repository, and keep fork pull
        requests off them. Plain registration to a single repository does not check this for you.</li>
        <li><strong>Name your own target.</strong> The defaults point at the author's organisation: pass
        <code>-Repository</code> or <code>-GitHubUrl</code>. The one-command setup downloads and runs a script from
        the <code>main</code> branch, so read it first.</li>
        <li><strong>Not self-healing.</strong> If the Windows supervisor itself dies, it stays down until you start it.
        Automatic setup has not yet been accepted on a clean machine.</li>
      </ul>
    </div>
    <p class="actions">
      <a class="button" href="${runners}#readme">Runners guide</a>
      <a href="${runners}/blob/main/docs/windows-two-runners.md">Windows setup</a>
    </p>
  </section>

  <section id="status">
    <h2>Status and limits</h2>
    <table>
      <thead><tr><th>Subject</th><th>Today</th></tr></thead>
      <tbody>
        <tr><td>Releases</td><td>Neither repository has a release or a tag. You run the scripts from a clone.</td></tr>
        <tr><td>Licence</td><td>Neither repository has a licence file. The source is public to read; no permission to
        reuse it is stated.</td></tr>
        <tr><td>Versions</td><td>The reusable workflow example follows <code>main</code>. Pin it and
        <code>runner_ref</code> to a commit you have tested.</td></tr>
        <tr><td>Platform</td><td>Windows host with Hyper-V, and a Windows 11 guest.</td></tr>
        <tr><td>Updates</td><td><code>ApplyUpdate</code> applies a package directly. It does not exercise your app's
        update check or signature verification.</td></tr>
        <tr><td>Data</td><td>An upgrade check proves only that the files you list in <code>PreservedFiles</code>
        survived.</td></tr>
        <tr><td>Packaging</td><td>The release packaging script names the author as <code>SubZeroDev</code>; change it
        for your own apps.</td></tr>
      </tbody>
    </table>
  </section>
</main>
<footer>SubZeroDev.Automation by <a href="https://subzerodev.com/">SubZeroDev</a></footer>
`;

export default defineLandingPage({
  styles: ["site/page.css"],
  routes: [
    {
      path: "/",
      body,
      metadata: {
        title: "SubZeroDev.Automation: test Windows installers on a VM you can reset",
        description:
          "PowerShell scripts that install, launch and uninstall a Windows app on a disposable Hyper-V VM and collect the evidence.",
        canonicalUrl: "https://automation.subzerodev.com/",
        icons: [{ rel: "icon", href: "/mark.svg", type: "image/svg+xml" }],
      },
    },
  ],
});
