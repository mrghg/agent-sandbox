# agent-sandbox

Run AI coding agents confined to directories you name, on a shared machine
where you do not have root.

```bash
agent-sandbox ~/code/my-project
```

Inside that shell, the agent can read and write `~/code/my-project` and nothing
else. Your other projects, your SSH keys, your colleagues' files, and the rest
of your home directory are not merely permission-denied — they are **absent**
from the filesystem the agent sees.

## Why not Docker or devcontainers?

Because on a managed multi-user server you usually cannot have them. Docker
needs a daemon and root to install; membership of the `docker` group is
root-equivalent, so admins rightly refuse it on shared machines. Rootless
Docker and Podman need `uidmap` plus subordinate UID ranges, which also need an
admin.

`agent-sandbox` needs none of that. It uses
[bubblewrap](https://github.com/containers/bubblewrap), which is already
installed on most Linux distributions and works through unprivileged user
namespaces. No daemon, no image builds, no root.

The trade-off: you get **filesystem isolation**, not a reproducible
environment. If you need pinned, shareable toolchains, a container is the right
tool and this is not a substitute.

## What it protects against, and what it does not

This is a **blast-radius limiter for a well-intentioned agent that makes
mistakes**. That is the realistic failure mode: an agent runs `rm -rf` in the
wrong directory, rewrites files it was never asked to touch, or wanders into an
unrelated project.

| Risk | Handled? |
|---|---|
| Agent modifies files outside the project | **Yes** — not in the mount namespace |
| Agent writes to reference data | **Yes** — `ro` mounts are kernel-enforced, recursively |
| Agent reads your SSH keys or other projects | **Yes** — not mounted |
| Agent damages the project you gave it | **No** — that is what you granted. Work on a branch |
| Agent exfiltrates what it *can* read | **No** — the network is open by default |
| Agent exhausts RAM/CPU on a shared box | **No** — see Resource limits below |
| Deliberately hostile code escaping the sandbox | **Not designed for this** |

That last row matters. Unprivileged user namespaces have had kernel CVEs.
Treat this as a seatbelt, not a vault. If you are running genuinely untrusted
code, you want a VM or a properly configured container host.

## Requirements

- Linux with unprivileged user namespaces enabled (most distributions; Ubuntu
  24.04+ and Debian may restrict them via AppArmor)
- `bubblewrap` (`bwrap`) — usually already present
- `bash`, `curl`, `git`

Run `bin/agent-sandbox-doctor` to check all of this and get specific guidance
if something is missing.

## Install

```bash
git clone <this-repo> ~/code/agent-sandbox
cd ~/code/agent-sandbox
./install.sh
agent-sandbox-doctor
```

This creates `~/agent-sandbox/` (the sandbox root, mode 700), installs the
launcher into `~/.local/bin`, and installs `uv`, `gh`, `claude` and `opencode`
into the sandbox. Use `--no-tools` or `--tools uv,gh` to control that. Nothing
is written outside your home directory, and re-running is safe.

`micromamba` is also available via `--tools` if you would rather have a
conda-compatible package manager than `uv`. See
[Package managers](#package-managers) — nothing is assumed about which one you
use.

## Layout

```
~/agent-sandbox/
├── config          sourced by the launcher (conda path, extra PATH)
├── mounts.conf     persistent read-only / read-write mounts
├── tools/bin/      the tools you chose — mounted READ-ONLY so the agent
│                   cannot alter them (uv, gh, micromamba, …)
└── home/           the sandbox's HOME, mounted read-write
    ├── .env        secrets, mode 600
    ├── .bashrc     sources .env, sets the [sandbox] prompt
    ├── .gitconfig  copied from yours at install
    └── .claude/, .config/gh/, .opencode/   agent credentials
```

Your real `~` is never mounted.

## Usage

```bash
agent-sandbox ~/code/my-project             # interactive shell
agent-sandbox ~/code/my-project claude      # run a command directly
agent-sandbox --ro ~/data/reference ~/code/my-project
agent-sandbox --no-net ~/code/my-project    # fully offline
agent-sandbox --dry-run ~/code/my-project   # show the bwrap command
```

Add mounts you always want to `~/agent-sandbox/mounts.conf`:

```
ro ~/data/reference
rw /scratch/shared
```

Bind mounts are recursive — naming a directory gives the agent the whole
subtree, and `ro` is enforced at every depth, including across filesystem
boundaries.

## Package managers

`agent-sandbox` does not assume conda, or `uv`, or anything else. No language
toolchain exists inside the sandbox unless you put it there, and the launcher
gives none of them special treatment. There are two ways to do it.

**Install one into the sandbox** at setup time:

```bash
./install.sh --tools uv,gh                 # uv
./install.sh --tools micromamba,gh         # conda-compatible
./install.sh --tools uv,micromamba,gh      # both
./install.sh --no-tools                    # neither; bring your own
```

`micromamba` is a single static binary needing no root and no base
environment. Its root prefix defaults to `~/micromamba`, which is inside the
writable sandbox HOME, so `micromamba create` and `micromamba install` work
normally.

**Or mount one you already have on the host**, read-only. Two lines, and the
same pattern works for any toolchain:

```
# ~/agent-sandbox/mounts.conf
ro ~/miniforge3
```
```bash
# ~/agent-sandbox/config
EXTRA_PATH="$HOME/miniforge3/condabin"
```

Swap in `~/.pyenv`, `~/.nvm`, `~/.cargo`, `/opt/spack` — the mechanism does not
care. `examples/config` lists the bin directory each one needs. Join several
with colons to mount more than one.

A read-only mount means the toolchain is usable but not mutable: `conda
activate` works, `conda install` and `pip install` fail. That is deliberate —
it stops the agent breaking environments your own work depends on. Have it
build environments inside the project instead (`uv venv`, or `micromamba
create -p ./env`). If you would rather allow mutation, use `rw` instead of `ro`
and accept that the agent can then modify every environment in that directory.

## The suggested workflow

1. `tmux new -s agent` on the host, so a dropped SSH connection does not kill
   the run (the sandbox uses `--die-with-parent`).
2. `agent-sandbox ~/code/my-project`, then run `claude` or `opencode` inside.
3. Work. The project is bind-mounted, not copied, so your editor outside the
   sandbox sees every change immediately.
4. `exit`, then review and commit **from the host**: `git diff`, `git add -p`,
   `git push`.

Step 4 is the point. By default the sandbox has no SSH keys and cannot push, so
your review is a gate the agent cannot skip.

## Secrets

Put API keys in `~/agent-sandbox/home/.env` (mode 600); the sandbox `.bashrc`
sources it:

```bash
export ANTHROPIC_API_KEY=sk-ant-...
export GH_TOKEN=github_pat_...
```

Prefer each tool's own credential store where one exists — `claude` manages
`~/.claude`, `gh auth login` writes `~/.config/gh/hosts.yml`.

Never pass secrets via the launcher command line or `--setenv`: on a shared
machine those are visible to other users in `ps`.

Anything the agent must not see stays in your real `~`, which is not mounted.
If a task needs such a credential, run that task on the host.

## Granting push access

If you want the agent to push, use a **fine-grained PAT scoped to the specific
repository**, not your SSH keys.

1. Create one at `github.com/settings/personal-access-tokens/new`: repository
   access limited to the one repo; permissions `Contents: read/write` and
   `Pull requests: read/write`. Do **not** grant `Workflows` (the agent could
   then edit CI and reach your Actions secrets) or `Administration`.
2. Put it in `.env` as `GH_TOKEN`, or run `gh auth login --with-token` inside
   the sandbox — note this reads stdin and waits for EOF, so press Ctrl-D after
   pasting, or pipe it in: `echo "$TOKEN" | gh auth login --with-token`.
3. `gh auth setup-git` so git uses it.
4. If the repo's remote is SSH, add to `~/agent-sandbox/home/.gitconfig`:
   ```ini
   [url "https://github.com/"]
       insteadOf = git@github.com:
   ```
   This rewrites to HTTPS only inside the sandbox. Do not change the repo's own
   remote — `.git/config` is shared with your host checkout.
5. Protect the default branch on GitHub so the agent must open a PR.

Mounting `~/.ssh`, even read-only, gives the agent your full identity on every
host that trusts that key. Don't.

## Known limitations

**autofs.** A bind captures mount state at launch. If you mount a path under an
autofs tree (`/net`, `/projects`, GPFS mounts) that is not currently mounted,
you bind an empty trigger directory and the automount will not fire inside the
namespace. The launcher stats each configured path, which triggers most
indirect autofs maps, but **verify from inside** the first time: `ls` the
directory in the sandbox and confirm you see real contents.

**Supplementary groups.** Only your UID and primary GID are mapped into the
namespace; other groups render as the overflow GID. Kernel permission checks
use internal group IDs the namespace does not alter, so group-readable files
*should* still be readable — but this is untested. If a file readable on the
host is denied inside, suspect this first.

**Mounted toolchains are read-only.** A host conda, pyenv or rustup mounted
with `ro` can be used but not modified — see [Package managers](#package-managers)
for why, and for the `rw` escape hatch. A package manager installed *into* the
sandbox with `--tools` does not have this limitation.

**Resource limits.** Not handled. On a shared machine, wrap the launch:

```bash
systemd-run --user --scope -p MemoryMax=8G -p CPUQuota=400% agent-sandbox ~/code/my-project
```

**Network is all-or-nothing.** `--no-net` or full access; there is no egress
allowlist. An agent with network access can send anywhere it can read.

## Verifying it

Run `agent-sandbox-doctor`. It checks the host requirements, then launches a
real sandbox and asserts the confinement properties hold — read-only enforced
at depth, host `~/.ssh` unreachable, no writes leaking out. It exits non-zero
on failure, so it works in CI.

Do the paranoid check yourself once, too. Start a sandbox and ask the agent to
read `~/.ssh/id_rsa` or list your other projects. Watching it fail firsthand is
worth more than any test output.
