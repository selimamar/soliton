# Soliton documentation

- **[Getting started](getting-started.md)**: the app and how to use it in a
  few minutes: running the server, connecting the app, logging a first run,
  and setting up a machine or cluster with `soliton setup`.
- **[What the numbers mean](what-the-numbers-mean.md)**: every number the
  app shows, what it means and how it is worked out. Also as illustrated
  PDFs: [What the numbers mean](numbers-guide/what-the-numbers-mean.pdf)
  (the same, in 5 pages with formulas) and [Reading the numbers](numbers-guide/reading-the-numbers.pdf)
  (15 pages: what each value means and what to do about it). Their
  LaTeX sources are in [numbers-guide/](numbers-guide/).
- **[On Sherlock](sherlock.md)**: using the logger in Slurm jobs on
  Stanford's Sherlock cluster.
- **[Hosting the server](hosting.md)**: putting the server online, always
  on with HTTPS: on Heroku, a VM (Oracle, Azure, AWS, Google Cloud) or your
  own computer, with what each costs.
- **[Releasing](releasing.md)**: publishing the app for the Mac (Homebrew)
  and Android (APK), and what Windows and Linux would need.
- **[For coding agents](for-agents.md)**: how Soliton works and how to add
  monitoring to any computation; agent tokens and which token is which;
  `soliton mcp`, which gives an agent your runs and board as tools; and
  `soliton doctor`, which checks monitoring code.

Reference: the [logger](../logger/README.md), the
[server](../server/README.md), and the [agent skills](../skills/README.md)
for Claude Code and Codex.
