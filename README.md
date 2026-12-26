# Strongbox

Strongbox keeps the secrets of your own projects on your Windows PC: API keys, tokens, database addresses. Each secret
is one file with its notes beside it, and Windows encrypts the value for your account. A program gets a secret in its
environment without anyone seeing it. Strongbox also sends secrets to the places that need them, and makes encrypted
backups by itself.

It has three parts: the command `strongbox`, a PowerShell module and a web page on your own PC. Logins for ordinary
websites belong in a password manager, not here.

## Contents

- [What it protects against, and what not](#what-it-protects-against-and-what-not)
- [Install](#install)
- [Text to paste to an agent](#text-to-paste-to-an-agent)
- [Commands](#commands)
- [Notes and project files](#notes-and-project-files)
- [Sending to Railway, a host and pods](#sending-to-railway-a-host-and-pods)
- [Web page](#web-page)
- [Backups](#backups)
- [Restoring on a new PC](#restoring-on-a-new-pc)
- [PowerShell module](#powershell-module)
- [Where things are](#where-things-are)
- [Uninstall](#uninstall)
- [Tests](#tests)
- [License](#license)

## What it protects against, and what not

**The guard rails prevent accidents. They do not stop an attacker.** Any program that runs under your Windows account
can read the whole store.

What it does:

- The values on disk can be opened only under your Windows account. A copy of the files is of no use elsewhere.
- `strongbox run` gives a program its secrets and replaces them in the output with `[strongbox:NAME]`, whether the
  program succeeds or fails.
- Showing a secret is refused when nobody is at a terminal, unless `--real` is given. The made-up secret
  `tools.StrongboxSelfTest` is always allowed.
- Every read of a value by a program, a person or the web page is noted in `reads.log`, without the value.

What it does not do:

- **A program that has a secret can do anything with it.** `strongbox run` hides values in the output. It does not
  control what the program sends or writes to a file.
- **Masking finds a value only as it is.** These show:
  - a value in another form, such as base64, or with characters escaped for JSON;
  - a value cut short, as a table does with a long column: the part it prints is not masked;
  - a value under four characters. A line that short in a longer value is masked only as part of the whole value.
- **The Claude Code hook masks the output of successful commands only.** A command that fails, or a background command
  whose output is read later, shows it unmasked. `strongbox run` masks in both cases. See
  [the hooks](#the-claude-code-hooks).
- **A copy that was sent is out of its hands.** A file on a host holds the values as plain text that the login there can
  read. Assume that pod variables are visible to everyone who can open your RunPod account. That was not checked.
- **A fire or theft at home could take the PC and the Pi together**, if the host for your backups is a Raspberry Pi in
  the same home. See [Backups](#backups) for a copy elsewhere.
- **Once the web page's token is saved in a browser, anyone or anything that controls that browser can reveal
  secrets.** That includes an extension, or an agent that can use the browser.

## Install

You need Windows, PowerShell 7 and Git. Clone this repository, open PowerShell in its folder, and run:

```powershell
pwsh -NoProfile -File Install-Strongbox.ps1
```

This makes a complete copy for your account, so the folder you cloned is not needed to run it. It also:

- creates an empty store, with the made-up secret `tools.StrongboxSelfTest` in it;
- installs `age`, which encrypts the backups, through winget, and the PowerShell module Pode, which the web page runs on;
- puts the command `strongbox` in your PowerShell profile and on your PATH, for PowerShell, Git Bash and cmd;
- registers a hidden task that makes a backup each day.

Running it again repairs the copy, or changes nothing. If `age` or Pode cannot be installed, it says so and what to do,
and the rest works.

Open a new window, and try:

```powershell
strongbox help
strongbox check
strongbox get tools.StrongboxSelfTest
```

Then set up the [backups](#backups). Until you do, the store exists on this PC only.

## Text to paste to an agent

```text
This PC keeps secrets in Strongbox. Run `strongbox help` to see whether it is there. If it is not, tell me, and do not
install it yourself.

- Run a program that needs secrets with `strongbox run -- <command>`, from inside its repo. The program gets the secrets
  that the repo's strongbox.json declares as environment variables, and they are masked in its output.
- To see which secrets exist, use `strongbox list`. To see whether this repo has all it needs, use `strongbox check`.
  Neither shows a value.
- If a program needs a secret that strongbox.json does not declare, add it there: its name, the variable and what it is
  for. Never write a value into a file, a command or the chat.
- If a script of ours must read a secret itself, assign it and do not print it:
  $env:EXAMPLE_API_KEY = Get-StrongboxSecret -Name 'EXAMPLE_API_KEY'
- Do not print a secret with `strongbox get` or `strongbox reveal`, and do not use --real to get around a refusal.
- If a secret is missing, ask me to run `strongbox set <name>` in my own terminal. For a new random password you can run
  `strongbox generate <name>`, which does not show it.
- To try out a command, use the made-up secret tools.StrongboxSelfTest.
- Leave the web page, its token and the recovery key to me.
```

### The Claude Code hooks

Two hooks add to this in Claude Code. They belong to your Claude Code settings and are not part of this repository, and
`Install-Strongbox.ps1` does not install them. Without them, Claude Code has only the guard rails above.

- One refuses a command that would show a value, and names the safe form to use. In a subagent it refuses every command
  that reads, changes, sends or backs up a real secret.
- The other masks values that were read during a command in the output that Claude sees. It covers successful commands
  only, as described [above](#what-it-protects-against-and-what-not).

## Commands

`strongbox help` lists every command and option. The names in the examples are made up.

Store a secret. Without a value, it asks for one and hides what you type:

```powershell
strongbox set example-app.database-url --purpose 'Database of the example app' --owner 'example-app'
strongbox set EXAMPLE_API_KEY --from-clipboard
Get-Content -Raw signing-key.pem | strongbox set example-app.signing-key -
strongbox generate example-app.session-key --length 40
```

- `--from-clipboard` clears the clipboard afterwards. The program you copied from may have left a copy in the Windows
  clipboard history, which opens with Win+V.
- `-` takes the value from the pipeline or stdin.
- `generate` stores a random password without showing it, and replaces an existing secret only with `--force`.
- A value can also be the word after the name. It can then stay in the history of your shell. In PowerShell, put single
  quotes around it, also around a number. PowerShell changes some words that have no quotes, and `set` refuses a value
  that may have been changed.

Look at what is there. None of these shows a value:

```powershell
strongbox list
strongbox check
strongbox sent
```

`check` opens every secret, and looks whether the store has those that the current repo needs and whether the backups are
well.

Change the notes, copy a value to the clipboard for 30 seconds, or remove a secret:

```powershell
strongbox note example-app.database-url --purpose 'Main database of the example app'
strongbox reveal example-app.database-url
strongbox remove example-app.session-key
```

`strongbox get <name>` prints a value, for a person at a terminal or a script that catches it. In a script, prefer
`strongbox run` or the [PowerShell module](#powershell-module).

Git Bash's own window does not count as a terminal. To type a value, show one, or make a key or a token, use PowerShell
or Windows Terminal.

## Notes and project files

Each secret has two notes, a purpose and an owner. They lie beside the value and are not encrypted, so never put a secret
in them. The store is the only list of secrets.

A repo declares what it needs in `strongbox.json` at its root. The file holds names and no values, so commit it:

```json
{
  "secrets": [
    { "name": "example-app.database-url", "env": "DATABASE_URL", "purpose": "Database of the example app" },
    { "name": "EXAMPLE_API_KEY", "purpose": "Calls to the example service" },
    { "name": "example-app.debug-token", "env": "DEBUG_TOKEN", "optional": true }
  ],
  "targets": {
    "web": {
      "kind": "railway",
      "project": "00000000-0000-0000-0000-000000000000",
      "environment": "production",
      "service": "web",
      "secrets": ["DATABASE_URL", "EXAMPLE_API_KEY"]
    },
    "pi": {
      "kind": "ssh",
      "host": "my-pi",
      "path": ".config/strongbox/example-app.env",
      "secrets": ["DATABASE_URL"]
    },
    "pod": {
      "kind": "run",
      "secrets": ["EXAMPLE_API_KEY"]
    }
  }
}
```

- `env` is the variable a program gets. Without it, the name itself is used if it can be a variable name. If it cannot,
  `check` still looks for the secret, and `run` and `send` skip it.
- `optional` marks a secret that may be absent. If any other one is absent, nothing is started or sent.
- `targets` are the places that get a copy. Each lists the variables it needs, by their `env`.

Run a program from anywhere inside the repo:

```powershell
strongbox run -- npm test
strongbox run --target pi -- npm start
```

Without `--target`, the program gets every secret of the file that has a variable. With it, the program gets those of one
target. The exit code is that of the program. In PowerShell, a `--` that belongs to the program needs another one before
it, as in `strongbox run -- npm test -- --watch`.

The same works in Git Bash:

```bash
strongbox run -- npm test
strongbox set example-app.signing-key - < signing-key.pem
```

A secret can belong to one project. Inside that repo it is used in place of a global secret of the same name:

```powershell
strongbox set EXAMPLE_API_KEY --scope project
strongbox reveal 'EXAMPLE_API_KEY::example-owner/example-app'
```

Its full name is `NAME::owner/repo`, taken from the address of the repo's `origin`. The full name works in any folder.

## Sending to Railway, a host and pods

A target receives the secrets its entry in `strongbox.json` lists, and no others.

```powershell
strongbox send web
strongbox send pi
strongbox run --target pod -- python start_pod.py
strongbox sent
```

- **Railway** (`railway`). Sets each variable through the Railway command line, which must be installed and signed in.
  It never deploys, so redeploy the service yourself. It never deletes a variable: one that you take off the list stays
  at Railway until you delete it there.
- **A host such as a Raspberry Pi** (`ssh`). Replaces one file with lines of the form `NAME='value'`, which only the login
  on the host can read. If the send is cut off, the old file stays whole. The path starts at the login's home. `ssh` must
  be able to log in without asking anything. A value with a line break or a single quote is refused.
- **A pod** (`run`). The values go to the command that starts the pod, and that command must pass them on.

`strongbox sent` lists what each target received and whether it is still current. After you change a secret, its copies
show as out of date until you send them again. A send that was cut off shows as "may hold".

## Web page

The page lists the secrets, and can search, reveal, copy, add, edit and delete them. Its server listens on 127.0.0.1
only, so no other machine can reach it.

```powershell
strongbox serve start
strongbox serve token
```

`start` takes about 7 to 13 seconds and shows the address. `token` makes a new token and copies it for 60 seconds. Paste
it into the page under Settings and press Reload. The browser then remembers it. Anyone or anything that controls that
browser can now reveal secrets.

- `serve token` works only for a person at a terminal, and refuses a terminal that Claude Code started. Strongbox keeps
  a hash of the token and not the token itself. A new token ends the old one, so make one if you think someone else has it.
- A revealed value closes after 15 seconds. A copied one is taken off the clipboard after 30.
- Each reveal and copy is noted in `reads.log`, and each save and delete in `page.log`. Neither holds a value.

See whether it is running, or stop it:

```powershell
strongbox serve status
strongbox serve stop
```

The page uses port 443 with a certificate and port 80 without one. Add `--port N` to `start`, `stop` and `status` for
another port.

### HTTPS and strongbox.local

Without a certificate, the page is at `http://127.0.0.1`. For `https://strongbox.local`, do this once on each PC, in the
folder you cloned. The first line needs PowerShell as administrator. The second does not:

```powershell
Add-Content -Path "$env:WINDIR\System32\drivers\etc\hosts" -Value "127.0.0.1 strongbox.local"
pwsh -NoProfile -File ui/New-StrongboxCert.ps1
```

The script makes a certificate for that one name and makes Windows trust it for your account. Windows asks whether to
install the certificate: answer Yes. Then stop the page and start it again. Port 80 then leads to the HTTPS address.

`Tests/rehearsal/Invoke-PageRehearsal.ps1` checks HTTPS on GitHub, with a client of its own and not with a browser.

## Backups

A backup holds every secret with its notes, and the list of what was sent where. `age` encrypts it for two keys: the
recovery key, which only you have, and a check key that stays on this PC.

You need a host that `ssh` can log in to without asking anything, such as a Raspberry Pi. Set the backups up once, in a
terminal:

```powershell
strongbox backup key
strongbox backup host my-pi
strongbox backup now
strongbox backup status
```

`backup key` makes the recovery key, copies it once for you to save in Google Password Manager, and has you paste it back.
**Without the recovery key, nobody can open a backup on another PC.** It is not kept on this one.

From then on this happens by itself:

- Every change to the store is followed by a backup, here and on the host. It counts as good only after it was opened
  and compared with the store.
- A task runs each day at 12:00, or later if the PC was off. It also fetches the newest copy from the host, opens it and
  compares it. You must be signed in to Windows for it to run.
- If backups fail or are overdue, most `strongbox` commands and the web page say so in one line. A failed daily run also
  shows a Windows notification. Do not go by Task Scheduler, which shows success for a failed run too. Use
  `strongbox backup status`.

No backup is ever deleted, so old ones still hold secrets that you removed. The files are in
`%LOCALAPPDATA%\Strongbox\backups`, and in the folder `strongbox-backups` on the host.

A fire or theft at home could take the PC and the Pi together. Now and then, copy the newest `.age` file to a place
outside your home. It is encrypted, and it opens with the recovery key.

Keep the host's address, your login name and its password beside the recovery key. A new PC has no `ssh` key that the
host knows, so without them you cannot fetch a backup from it.

Try a restore without touching the store. It asks for the recovery key:

```powershell
$file = Get-ChildItem "$env:LOCALAPPDATA\Strongbox\backups\*.age" | Sort-Object Name | Select-Object -Last 1
strongbox backup restore $file.FullName --into "$env:TEMP\strongbox-trial"
Remove-Item "$env:TEMP\strongbox-trial" -Recurse
```

It says how many secrets it restored.

## Restoring on a new PC

You need the recovery key from Google Password Manager, and a backup.

1. Install PowerShell 7 and Git. Then let this PC log in to the backup host with a key, because Strongbox never answers a
   password question. Make a key without a passphrase, and add the line that the second command shows to
   `~/.ssh/authorized_keys` on the host. Log in there with its password, or use its own keyboard:

   ```powershell
   ssh-keygen -t ed25519
   Get-Content "$HOME\.ssh\id_ed25519.pub"
   ```

   Log in once by hand and confirm the host's name. After that, this must end without a question or an error:

   ```powershell
   ssh -o BatchMode=yes my-pi exit
   ```

   `my-pi` is a name from your `ssh` configuration. `login@address` works in its place, here and in step 3.
2. Clone this repository, open PowerShell in its folder, and install Strongbox:

   ```powershell
   pwsh -NoProfile -File Install-Strongbox.ps1
   ```

3. Open a new window. Fetch the newest backup and restore it. The last line asks for the recovery key:

   ```powershell
   strongbox backup host my-pi
   $file = strongbox backup fetch
   strongbox backup restore $file
   ```

   Until step 4 is done, commands say that there are no backup keys.

   If the host is gone too, leave out its part of step 1 and the first two lines here, and give `restore` the path of a
   backup file that you kept elsewhere. Before step 4, name a new host with `strongbox backup host <host>`. Without one,
   `backup now` keeps a backup on this PC only and ends with an error, and `strongbox check` does not say that backups
   are not set up.

4. Make a new recovery key for this PC, back up, and check:

   ```powershell
   strongbox backup key
   strongbox backup now
   strongbox check
   ```

   Keep the old recovery key as well. The older backups open with no other key.

The web page needs a new token: run `strongbox serve token`.

The same `restore` repairs a store on a PC you still have. It adds what is missing, replaces what is damaged, and leaves
healthy secrets alone. With `--force` it replaces those too, and names each one that was changed after the backup.

## PowerShell module

For scripts that read a secret themselves:

```powershell
Import-Module Strongbox
$env:EXAMPLE_API_KEY = Get-StrongboxSecret -Name 'EXAMPLE_API_KEY'
$debugToken = Get-StrongboxSecret -Name 'example-app.debug-token' -Optional
Import-StrongboxSecretEnv -Map @{ DATABASE_URL = 'example-app.database-url' }
Test-StrongboxSecret -Name 'EXAMPLE_API_KEY'
```

- A missing secret is an error whose id starts with `GetSecretNotFound`. Every other failure has another id, so a script
  can tell "not there" from "cannot be read".
- `-Optional` gives null for a missing secret, and still fails when the store cannot be read.
- `Test-StrongboxSecret` gives false only when the store works and has no such secret.

See the other functions with:

```powershell
Get-Command -Module Strongbox
Get-Help Send-StrongboxSecret -Full
```

## Where things are

The program is in `Documents\PowerShell\Modules\Strongbox`. Your data is in `%LOCALAPPDATA%\Strongbox`, or in the folder
that the variable `STRONGBOX_HOME` names.

| In that folder | What it holds |
|---|---|
| `store` | One file for each secret. Only the value is encrypted |
| `backups` | The encrypted backups |
| `sent` | What each target received, without values |
| `reads.log` | Each read: time, name, use, program and folder |
| `page.log` | Each save and delete on the web page |

## Uninstall

In the folder you cloned:

```powershell
pwsh -NoProfile -File Uninstall-Strongbox.ps1
```

This stops the web page on its usual ports and removes the program, the command and the daily task. If the page runs on
another port, stop it first with `strongbox serve stop --port N`. Your secrets and backups stay where they are. So do
`age`, Pode, the page's certificate and its line in the hosts file.

## Tests

The tests need Pester 5 or newer, Pode 2.14.1, `age` and Git. They use throwaway folders and never your store. Run one
file, or leave out its name to run all of them, which takes much longer:

```powershell
pwsh -NoProfile -Command "Invoke-Pester -Path Tests/Surface.Tests.ps1"
```

## License

[MIT](LICENSE)
