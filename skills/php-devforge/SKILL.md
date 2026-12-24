---
name: php-devforge
description: >-
  Use when working on a PHP project served by PHP DevForge — a local Docker
  environment that serves every project under one folder at https://<name>.<dev
  domain> (phpforge.dev by default) with PHP-FPM 8.3/8.4/8.5 (8.6 as a preview), Postgres, MariaDB
  and a mail catcher. Covers running composer, pnpm, npm and artisan inside the
  right container with `forge run`, working out a project's URL, database and
  SMTP settings, reading logs, and managing PHP versions, optional services,
  certificates and DNS.
---

# PHP DevForge

A Docker Compose stack that serves any PHP project dropped into one folder,
under an automatic wildcard HTTPS domain. There is no per-project configuration:
the URL determines the document root and the PHP version.

Everything below is driven by one command, `forge`, which runs **on the host**.

## Is this project served by PHP DevForge?

Any of these means yes:

```bash
forge status                  # prints the domain, the PHP versions and what runs
forge url                     # the URL of the project you are standing in
```

When you need values rather than a summary, ask for JSON instead of parsing the
text: `forge status --json` (domain, PHP versions, every database that is on
with its host, port and credentials, mail, running containers), `forge url
--json` (url, docroot, `by_version`, and `reachable`/`problem` when the folder
cannot have one) and `forge tunnel status --json` (public URLs).

- `forge status` succeeds, and the project directory is under the `projects:`
  path it prints (`PROJECTS_DIR`).
- The project is reachable at a `*.phpforge.dev` URL (or whatever `domain:` says).

`forge` lives on the host `PATH` (usually `~/.local/bin/forge`) and talks to
the host's Docker. If your commands run in a sandbox, it may hide either one:
`forge: command not found`, or a permission error on the Docker socket. Then
run `forge` outside the sandbox, however your agent allows that, instead of
hard-coding a path or prepending `export PATH=...` -- keeping `forge` as the
first word is what lets a prefix-based allowlist approve it. Only if it is
genuinely not installed, call the checkout's `bin/forge` (by default
`~/php-devforge-config/bin/forge`).

## Running commands in the project

**Use `forge run`. Do not call `docker exec` by hand.**

```bash
forge run composer install          # in the directory you are in
forge run pnpm run build
forge run php artisan migrate
forge run -p 8.3 php -v             # a specific PHP version
forge run -C projects/my-app pnpm build    # from anywhere
```

It works out the container, translates the host directory to the path the
container sees, runs the command as the right user in a login shell, and returns
the command's own exit status.

Four things it gets right that a hand-written `docker exec` does not:

- **The path is different inside.** The projects folder is bind-mounted at a
  fixed `/home/php-devforge/public_html`, so passing the host path to
  `docker exec -w` fails with `chdir ... no such file or directory`.
- **The user is `php-devforge`**, not root. Running as root leaves files you
  then need `sudo` to delete.
- **`bash -lc` is required.** Node, npm and pnpm come from nvm and are only on
  the PATH of a login shell — `docker exec php85dev pnpm build` is
  `command not found`, which reads like a missing dependency.
- **No TTY unless there is one.** `forge run` adds `-t` only when stdout is a
  terminal, so captured output has no escape codes and no `-it` error.

For an interactive session instead: `forge shell` (or `forge shell 8.3`), which
keeps your current directory when you are inside a project.

## Go projects

If the project is Go and lives under `GO_PROJECTS_DIR` (`forge status --json`
shows it as `"go":{"on":true,"dir":...}`), the same `forge run` runs in the Go
container: `forge run go test ./...`, `forge run go vet ./...`,
`forge run gofmt -l .`. Do not install Go tools into the project or call
`docker exec godev` by hand. If Go is off, tell the user `forge go on <folder>`
turns it on; do not run it yourself — it restarts containers.

## Apps that serve themselves (Go, Vite, Node)

A Go program, a Vite dev server or a Node server is served with `forge app`, not
by Apache from a folder:

```bash
forge app start <name> [-C DIR] [--port N] [--type go|vite|node] [--main ./cmd/x]
forge app ls --json        # name, type, port, running, pid, url, log
forge app logs <name>      # or read the "log" path from ls --json
forge url <name> --json    # {"type":"app","url":"https://<name>.<domain>",...}
forge app stop <name>   /   forge app rm <name>
```

`start` is idempotent: run it again after editing code (Go rebuilds and
restarts; nothing changed means nothing happens). A failed build exits 1 with
the compiler's errors on stderr and leaves the running version up. The program
must listen on `$PORT` (forge also sets `HOST=0.0.0.0`). For Vite 6+, the
project's `vite.config` needs `server.allowedHosts: ['.phpforge.dev']` or it
answers "Blocked request". Do not start dev servers by hand with `forge run` —
they die with the command and have no URL.

## Which URL serves this project

Two ways to reach the same code:

| URL | Serves |
|---|---|
| `my-app.phpforge.dev` | `sites/my-app` |
| `v2--api.phpforge.dev` | `sites/api/v2` |
| `public--my-app--projects.phpforge.dev` | `projects/my-app/public` |

The host name is the path with its segments **reversed** and joined by `--`,
under the projects folder. `sites/` holds one symlink per project and is tried
first, which is why a published project gets a short name.

To publish one:

```bash
forge link ~/php-devforge/projects/my-app/public       # -> https://my-app.phpforge.dev
```

`forge url` gives a project's address without publishing it — use that to find
out where something is served before creating a link.

It names the site after the project directory when the folder is `public`, makes
the symlink relative so it also resolves inside the containers, and refuses a
folder outside the projects directory — the containers can see nothing else.

## Trying a site on a real phone

```bash
forge tunnel                    # standing inside the project, uses this folder
forge tunnel ~/code/my-app/public   # or an explicit path, like forge link
forge tunnel my-app              # or an existing sites/ shortcut, if you have one
forge tunnel my-app --php 8.3    # pin a PHP version for this tunnel only
forge tunnel my-app --allowed-mail you@example.com   # only that address gets in
forge tunnel my-app --allowed-mail '*@example.com'   # or a whole domain
```

Never requires `forge link` first — a project you have not published under
`sites/` can be tunnelled directly. A throwaway `*.trycloudflare.com` URL, in
the foreground, gone when you close the window. No account and no credentials.

`--allowed-mail` (repeat it for more than one address) is a straight
pass-through to cloudflared's own flag, added in 2026.9.3: a visitor types
that email, gets a one-time PIN from Cloudflare, and your app never sees any
of it. Without it the URL is open to anyone who has it, which `forge tunnel`
says plainly on the way up.

Over your own Cloudflare domain instead, for hostnames that stay and several
sites at once:

```bash
forge tunnel login you.com                      # browser, once per domain
forge tunnel add my-app my-app.tunnel.you.com [--php 8.3]
forge tunnel on                                 # background, survives a restart
forge tunnel status | off
forge tunnel rm my-app
```

Behind a password: `forge tunnel add my-app my-app.you.com --protect` asks for a
user and password on the tunnel hostname only (the local name stays open, for
you to check in the browser). The password is set once by the user with
`forge tunnel auth set --basic <user>`; never run that yourself, never read or
print `custom/cloudflared/htpasswd`, and never ask the user for the password.
If `--protect` says no password is set, tell the user to run `auth set`. Data
from a real customer database belongs behind `--protect`. `forge tunnel status
--json` has `"protected"` per site. Running `add` again without `--protect`
leaves a protected site open — keep the flag on every `add` of that site.

Always give `add` the full hostname. Left out, it keeps the project's current one
or copies the domain only when every mapped site shares it, and errors otherwise;
`add` with no folder prints usage and does nothing. A different hostname *moves*
a live site — the old one stops answering and its DNS record is deleted — so
check `forge tunnel status` first, and do not run `add` to see its help (use
`forge tunnel --help`). `rm` deletes the site's DNS record too when it points at
this tunnel (never one pointing elsewhere); `--keep-dns` on `rm` or `add` keeps
it. Both change the user's live Cloudflare DNS, so run them only when asked.
`forge tunnel dns [--json]` lists the tunnel records in each logged-in domain as
in use, orphan or another tunnel's. It only reads. `forge tunnel dns prune`
deletes the orphans after asking; show the user `prune --dry-run` and never add
`--yes` unless they said to delete those records.

`status` also lists any quick tunnel currently running in another window, under
"running now, not added" — it was never given a stable hostname, so it is not
one of the rows above, just whatever `.tunnel/` currently holds that is not in
that list.

Three things it gets right that a hand-written `cloudflared` line does not:

- **It goes to the web server's HTTPS port, not port 80.** Over plain HTTP the app
  sees no TLS and builds `http://` links inside an `https://` page, so the browser
  blocks them or the redirects loop — and the usual cure is editing the app's
  trusted-proxy settings. Over 443 PHP gets `HTTPS=on` for real and the app needs
  no changes. The self-signed certificate is skipped, and no phone sees it: the
  public TLS is Cloudflare's.
- **It leaves the `Host` header alone.** The server picks the project from it,
  and a tunnel sends its own name, not under the dev domain — but rewriting
  that header (an earlier version did) made the app build every link from the
  rewritten name instead, which the phone can't reach. `forge tunnel` instead
  drops a symlink named after the tunnel's hostname under `.tunnel/` (a
  sibling of `sites/`, not nested in it), so the server resolves the public
  name straight to the project and the app sees its own real address.
- **PHP version follows you, even though the tunnel's hostname cannot carry
  a `--pNN` suffix.** `--php` writes the version to a same-named file next to
  the `.tunnel/` alias instead, and the Lua reads it from there for that host.

**Pick a PHP version per request** by suffixing the host: `my-app--p83.phpforge.dev`
runs the same code on 8.3. No configuration changes.

## Databases and mail

Nothing runs unless it is enabled. `forge db list` shows what exists and what is
on; `forge db on pg18` starts one.

| Service | From your code (container network) | From the host |
|---|---|---|
| `postgres16dev` / `17` / `18` | `postgres18dev:5432` | `127.0.0.1:5416` / `5417` / `5418` |
| `mariadb11dev` / `12` | `mariadb12dev:3306` | `127.0.0.1:3311` / `3312` |
| `mailpit` | `mailpit:1025`, no auth, no TLS | web UI at `https://mail.phpforge.dev` |

Credentials are `USER_DEV` and `PASSWD_DEV` in the checkout's `.env`
(`php-devforge` / `php-devforge01` unless changed), and the default database has
the same name as the user.

```php
new PDO("pgsql:host=postgres18dev;port=5432;dbname=php-devforge", $user, $pass);
```

Use the container name from PHP and the `127.0.0.1` port from host tools (`psql`,
a GUI client). The host ports encode the version so several can run at once.

## What is live and what needs a restart

- **Code is live.** The folder is bind-mounted; edits are served immediately.
  Never restart anything after changing PHP, JS or templates.
- **Needs `forge restart`:** the checkout's `.env`, files in `custom/php.d/` or
  `custom/<version>/php.d/`, and anything under `docker-library/`.
- **Needs nothing:** adding a project, adding a symlink in `sites/`. New host
  names resolve through a wildcard.

## Logs

```bash
forge logs                # everything, followed
forge logs 8.5            # one PHP version
forge logs apachedev      # one service
```

PHP warnings and fatals go to the container log, not to a file in the project.
A 500 with a blank page is almost always visible in `forge logs`.

## Managing the environment

```bash
forge start | stop | restart | status

forge php list                  # versions, and which are installed
forge php on 8.3                # install one (about 2 GB)
forge use 8.5                   # move the default version

forge profile list              # every optional service
forge db on pg18                # databases, same thing filtered
forge mail on                   # the mail catcher

forge images pull | build       # published images, or build locally
forge certs                     # regenerate the HTTPS certificates
forge dns status                # is the resolver pointed here?
```

8.6 is a **preview**: its Xdebug, Redis, APCu and Imagick are pinned
prereleases, so it can be installed (`forge php on 8.6`) and reached with
`--p86`, but never made the default. When something fails only on 8.6, suspect
one of those extensions before the project's code.

These rewrite the checkout's `.env` and restart what is needed. **Prefer them to
editing `.env` by hand** — `COMPOSE_PROFILES` and `PHP_VERSION` have to agree,
and the commands enforce that (`forge php off` refuses to remove the default
version, `forge use` installs the version it switches to).

Ask before running anything that changes the machine outside Docker: `forge
install`, `forge uninstall`, `forge certs` and `forge dns setup` touch the system
resolver or the trusted certificate store and need `sudo`.

## Adding a service of your own

A new service goes in **`docker-compose.local.yml`**, never in
`docker-compose.yml`. That file is gitignored and loaded automatically, so
`git pull` and `forge update` leave it alone; editing the tracked compose file
conflicts on the next update, which is the user's upgrade path.

A `profiles:` key is the whole registration — there is no list to add it to,
and `forge profile list` discovers it:

```yaml
services:
  redisdev:
    profiles: ["redis"]          # <- this line is the whole thing
    image: redis:7-alpine
    container_name: redisdev
    ports:
      - 127.0.0.1:6379:6379      # keep the 127.0.0.1: or Docker opens it on every interface
    restart: unless-stopped
```

It is born off: `forge profile on redis` starts it. From PHP, reach it by the
service name — containers share a network and compose gives each one that alias.
Use the `127.0.0.1` port only from host tools.

```php
$redis = new Redis();
$redis->connect('redisdev', 6379);
```

If the whole team needs it, it belongs in `docker-compose.override.yml` and a
pull request. `docker-compose.local.yml` does not travel.

## Things that will bite

- **`sudo` is never needed for project files.** The PHP containers adopt the
  host user's uid/gid, so `node_modules` and `vendor` belong to you.
- **A symlink out of the projects folder resolves to nothing** inside the
  containers, and the site 404s.
- **Under nginx there is no `.htaccess`.** The stack reads the front-controller
  `RewriteRule` out of it and routes accordingly (`NGINX_FRONT_CONTROLLER=auto`,
  the default), so Laravel, Symfony and WordPress work — but deny rules, headers
  and redirects in that file are ignored. Apache honours the whole file.
- **A 403 on a directory** means there is no `index.php` where the URL points —
  usually a site linked to the project root instead of its `public/`.
- **A 404 for a folder with capitals (`myApp`)** on Linux: browsers send the
  host in lowercase (`myapp.phpforge.dev`) and folder names are case-sensitive.
  `forge link` names the link in lowercase for that reason; a link made by
  hand, or a host spelling out the path (`public--myApp--projects`), needs a
  lowercase name too.
- **A page saying a PHP version is not installed** is not an error in your code:
  run `forge php on <version>`.
- **A service whose profile is off does not exist**, as far as compose is
  concerned: it is hidden from `docker compose config --services`, so
  `forge logs mariadb12dev` answers `Unknown service` and lists only what is on.
  That reads like a missing service; the fix is `forge profile on`, not a
  compose file edit.
- **Rebuilding a PHP image is expensive** (it compiles extensions and installs
  Node). Prefer `custom/php.d/*.ini`, which needs only a restart.

## Xdebug

Off by default. Inside a PHP container (`forge shell`):

```bash
xdebug                        # toggle for CLI and FPM
xdebug /path/to/script.php    # run one script with it on, then turn it back off
```
