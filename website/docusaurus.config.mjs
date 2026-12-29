const repository = "https://github.com/The-Running-Dev/SubZeroDev.Automation";

// docs/ is read both here and on GitHub. Links that leave docs/ are not pages on
// this site, so they point at the file on GitHub instead.
const outsideDocs = /\]\(\.\.\//g;

export default {
  title: "SubZeroDev.Automation",
  tagline: "Install and uninstall tests for Windows apps on a resettable Hyper-V VM",
  url: "https://automation.subzerodev.com",
  baseUrl: "/",
  trailingSlash: true,
  onBrokenLinks: "throw",
  onBrokenAnchors: "throw",
  favicon: "mark.svg",
  markdown: {
    format: "detect",
    preprocessor: ({ fileContent }) => fileContent.replace(outsideDocs, `](${repository}/blob/main/`),
    hooks: { onBrokenMarkdownLinks: "throw" },
  },
  presets: [
    [
      "classic",
      {
        docs: {
          path: "../docs",
          routeBasePath: "docs",
          // Named one by one, so that a dated report or a note added to docs/ is not published by accident.
          include: [
            "setup.md",
            "scenarios.md",
            "parameters.md",
            "vm-defaults.md",
            "ci.md",
            "results.md",
            "release-packages.md",
            "release-keys.md",
            "admin-session.md",
            "app-deploy.md",
            "repository-secrets.md",
            "settings-deploy.md",
          ],
          sidebarPath: "./sidebars.mjs",
          breadcrumbs: false,
        },
        blog: false,
        pages: false,
        theme: { customCss: "./docs.css" },
      },
    ],
  ],
  themeConfig: {
    colorMode: { defaultMode: "light", respectPrefersColorScheme: true },
    navbar: {
      title: "SubZeroDev.Automation",
      // The home page is the landing page, merged in after this build.
      logo: { alt: "", src: "mark.svg", href: "pathname:///", target: "_self" },
      items: [
        { type: "docSidebar", sidebarId: "docs", label: "Docs", position: "left" },
        { href: repository, label: "GitHub", position: "right" },
      ],
    },
    prism: { additionalLanguages: ["powershell", "json"] },
  },
};
