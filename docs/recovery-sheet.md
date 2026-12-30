<!doctype html>
<!-- To print: copy this file to a name that ends in .html, open the copy in Chrome or Edge, and print it on
both sides of one Letter page at 100 %, without headers and footers. It is filled in by hand, never on a computer.
The styles are in the tags because GitHub shows a style block as text. No line is empty, so that Markdown leaves the HTML alone. -->
<div style="font: 9.3pt/1.13 Arial, sans-serif; color: #000">
<table width="100%" cellpadding="0" cellspacing="0" style="font: inherit; line-height: inherit"><tr>
<td><b style="font-size: 16pt">Recovery sheet: how to get the passwords back</b></td>
<td align="right">belongs to: ______________________</td></tr></table>
<p style="margin: 3pt 0 4pt">The passwords are in <b>the vault</b>; its app is called Bitwarden. It runs on <b>the Lapis</b>, a small computer at the owner's home. Encrypted copies (backups) lie elsewhere. <b>The repo</b> is the page github.com/jpol34/strongbox, with all programs and instructions.</p>
<table width="100%" border="1" cellpadding="1" cellspacing="0" style="font: inherit; line-height: inherit; border-collapse: collapse; margin: 0 0 5pt">
<tr><td colspan="4" style="background: #ddd"><b style="font-size: 12pt">What happened?</b> Find your line, then do only that list, one step at a time.</td></tr>
<tr><td width="43%">The phone is lost or stolen</td><td width="7%" align="center"><b>A</b></td><td width="43%">The master password is forgotten</td><td align="center"><b>E</b></td></tr>
<tr><td>The PC is lost or stolen</td><td align="center"><b>B</b></td><td>The sync server is lost</td><td align="center"><b>F</b></td></tr>
<tr><td>The Lapis is broken, reset or does not answer</td><td align="center"><b>C</b></td><td>Everything is gone, or no device is at hand (side 2)</td><td align="center"><b>G</b></td></tr>
<tr><td>The Lapis was stolen</td><td align="center"><b>D</b></td><td>One of the two sheets is lost, or somebody else saw it</td><td align="center"><b>H</b></td></tr>
</table>
<p style="margin: 0 0 5pt; padding: 3pt; border: 1.5pt solid #000"><b style="font-size: 11pt">Paper rule.</b> If you change a password, code or key of side 2, write the new one <b>at once</b> on the sheet at hand, and on the other when you reach its holder (side 2). Cross the old one out, dated but readable. Throw no sheet away: older backups need it. After a new master password the owner also seals it again on the Lapis (<b>deploy/lapis/README.md</b> of the repo).</p>
<b style="font-size: 11pt">A. The phone is lost or stolen</b>
<ol style="margin: 1pt 0 3pt; padding-left: 17pt">
<li>On any computer, open <b>icloud.com/find</b>. Sign in (Apple, side 2). If it asks for a code, click <b>Find Devices</b>. Turn on Lost Mode.</li>
<li>Call the mobile company (side 2). Ask them to block the old SIM card and give you a new one with the same number.</li>
<li>On the new phone, sign in with the Apple line. If it asks for a code, choose "Didn't get a code?" or "Can't get to your devices?", then your number, or the second number on side 2. <i>The code comes as a text message or a call.</i></li>
<li>On a computer, open the vault's address with <b>/#/recover-2fa</b> typed behind it. Type the mail address, the master password and the vault's recovery code. <i>A page about two-step login opens: you are in.</i> To see the passwords, click "Vaults" at the left.</li>
<li>On the new phone, install <b>Google Authenticator</b>. On the computer: Settings, Security, Two-step login, turn on "Authenticator app", scan the picture. "View recovery code" now shows a new one. If the phone was stolen, also change the master password (B2). <b>Paper rule</b>.</li>
<li>On the phone, install the app <b>Bitwarden</b>. As server choose "self-hosted" and type the vault's address. Sign in.</li>
</ol>
<b style="font-size: 11pt">B. The PC is lost or stolen</b>
<ol style="margin: 1pt 0 3pt; padding-left: 17pt">
<li>The phone still has every password. On the new PC, open the vault's address and sign in. <i>You see the passwords.</i></li>
<li>If the PC was stolen: in the vault, under Settings, Security, change the master password. The phone then asks you to sign in again, with the new one. Then change the passwords of mail, bank, Apple and Google. For all of them: <b>paper rule</b>.</li>
<li>The PC also held <b>project secrets</b>, the keys of the owner's own programs. If it was stolen, take it off the sync (<b>docs/SYNC-API.md</b> of the repo, with the owner key), then change each. For the new PC, see <b>README.md</b> of the repo.</li>
</ol>
<b style="font-size: 11pt">C. The Lapis is broken, reset or does not answer</b>
<ol style="margin: 1pt 0 3pt; padding-left: 17pt">
<li>Do not sign out on the phone or the PC. Both keep a copy of the passwords that opens without the Lapis. New passwords wait.</li>
<li>Pull the Lapis's plug, put it back, wait 10 minutes, and open the vault's address. <i>If you see the sign-in page, you are done.</i></li>
<li>If the Lapis runs but the vault does not start after an update of its firmware or a change of "Secure Boot": the keys sealed to its hardware no longer open. No password is lost. <b>deploy/lapis/README.md</b> of the repo says how to seal new ones.</li>
<li>If it is broken or was reset, the same file says how to set it up (<b>paper rule</b>). To get passwords sooner, do list <b>G</b>.</li>
</ol>
<b style="font-size: 11pt">D. The Lapis was stolen</b> (from any other device, in this order)
<ol style="margin: 1pt 0 3pt; padding-left: 17pt">
<li>Sign in at <b>dash.cloudflare.com</b>. Under Networking, Tunnels, delete the tunnel. If the page refuses: open the tunnel, choose "Rotate token" with "Also disconnect existing replicas", then delete it. Make a new one for step 6.</li>
<li>Open <b>myaccount.google.com/connections</b>. Remove the app that saves the backups (name on side 2). The files stay.</li>
<li>Do not sign out on the phone: it shows the old passwords. Change those of <b>mail, bank, Apple and Google</b> first (<b>paper rule</b>), then of every login. Write them all on paper until step 6 is done.</li>
<li>On a computer in the same home as the Raspberry Pi, open Terminal or PowerShell and type <b>ssh NAME@ADDRESS</b> (its line on side 2). If asked, type <b>yes</b>, then the password. Type <b>nano ~/.ssh/authorized_keys</b>, delete the line that names the Lapis, press Ctrl-O, Enter, Ctrl-X. If this does not work, pull its plug and go on.</li>
<li>Change every project secret (what that is: B3). On the PC, <b>strongbox list</b> shows their names.</li>
<li>Set up a new Lapis with <b>deploy/lapis/README.md</b> of the repo. Make a new sync vault: first run <b>strongbox sync leave</b> on each device. Then change the master password (B2) and get a new recovery code (A4 and A5). <b>Paper rule</b>.</li>
</ol>
<p style="margin: 0 0 3pt"><b style="font-size: 11pt">E. The master password is forgotten.</b> It is on side 2. Type it exactly, with its blanks and capitals. If it fails, compare it with the second sheet. If no sheet has it, nobody can reset it, and the backups need it too: where a face or finger still opens the app, do not sign out, and copy the passwords to paper, mail first. For the rest, use "Forgot password" at each website (<b>paper rule</b>).</p>
<p style="margin: 0 0 3pt"><b style="font-size: 11pt">F. The sync server is lost.</b> No password is lost, and it can wait. See <b>server/README.md</b> of the repo.</p>
<b style="font-size: 11pt">H. A sheet is lost, or somebody else saw it</b> (a lost one counts as seen; <b>paper rule</b> for every step)
<ol style="margin: 1pt 0 0; padding-left: 17pt">
<li>Change the master password first, as in B2.</li>
<li>Get a new recovery code for the vault: do A4 to A6 with the phone you have. Only using the old code makes a new one.</li>
<li>New passwords and codes for mail, Google, Apple, Cloudflare and the mobile company. Lapis, Pi: as in D4, but type <b>passwd</b>.</li>
<li>Print two blank sheets (<b>docs/recovery-sheet.md</b> of the repo). On the PC, type <b>strongbox backup key --replace</b> and write the new recovery key on both. It prints a line <b>strongbox backup trust ...</b>: run that on every other device that makes backups (on the Lapis: <b>deploy/lapis/README.md</b>). Each one must show the new fingerprint.</li>
<li>Fill in the rest of both new sheets. Cross out the old ones, but keep them until every device uses the new key and each backup place has a new file, and as long as older backups are kept.</li>
<li>If somebody may have used the sheet: change every login (D3) and every project secret (D5), and make a new sync vault (D6).</li>
</ol>
</div>
<div style="font: 9.3pt/1.2 Arial, sans-serif; color: #000; break-before: page">
<p style="margin: 0 0 4pt"><b style="font-size: 13pt">Written by hand</b> &nbsp; Whoever holds this side can open everything: no photo, no scan. <b>Type something from it only where a step says so.</b> Fill in every line, also what is in the vault or on the phone, because this sheet has to work without both.</p>
<table width="100%" border="1" cellpadding="2" cellspacing="0" style="font: inherit; line-height: 1.1; border-collapse: collapse">
<tr valign="top" height="29"><td width="50%">Vault's address: https://</td><td>Vault's mail address:</td></tr>
</table>
<table width="100%" border="1" cellpadding="2" cellspacing="0" style="font: inherit; line-height: 1.1; border-collapse: collapse; margin-top: -1px">
<tr height="34"><td width="20%"><b>Master password</b><br>(blanks, capitals exactly)</td><td colspan="8"></td></tr>
<tr height="31"><td width="20%">Vault's recovery code<br>(32 characters)</td><td width="10%"></td><td width="10%"></td><td width="10%"></td><td width="10%"></td><td width="10%"></td><td width="10%"></td><td width="10%"></td><td width="10%"></td></tr>
</table>
<table width="100%" cellpadding="0" cellspacing="0" style="font: inherit; line-height: 1.1; margin: 3pt 0"><tr valign="top"><td width="50%" style="padding-right: 5pt">
<b>Recovery key</b>: opens the backups. 74 characters, 4 in a box
<table width="100%" border="1" cellpadding="1" cellspacing="0" style="font: inherit; border-collapse: collapse; table-layout: fixed; text-align: center">
<tr height="31"><td>AGE-</td><td>SECR</td><td>ET-K</td><td>EY-1</td><td></td></tr>
<tr height="31"><td></td><td></td><td></td><td></td><td></td></tr>
<tr height="31"><td></td><td></td><td></td><td></td><td></td></tr>
<tr height="31"><td></td><td></td><td></td><td valign="bottom" style="font-size: 7pt">(only 2)</td><td style="background: #ddd"></td></tr>
</table>
</td><td style="padding-left: 5pt">
<b>Owner key</b>: for the sync, empty if there is none. 52 characters
<table width="100%" border="1" cellpadding="1" cellspacing="0" style="font: inherit; border-collapse: collapse; table-layout: fixed; text-align: center">
<tr height="31"><td></td><td></td><td></td><td></td><td></td></tr>
<tr height="31"><td></td><td></td><td></td><td></td><td></td></tr>
<tr height="31"><td></td><td></td><td></td><td style="background: #ddd"></td><td style="background: #ddd"></td></tr>
<tr height="31"><td colspan="2" style="font-size: 7.5pt">Recovery key's fingerprint<br>(16, only to compare)</td><td colspan="3"></td></tr>
</table>
</td></tr></table>
<table width="100%" border="1" cellpadding="2" cellspacing="0" style="font: inherit; line-height: 1.1; border-collapse: collapse">
<tr style="background: #ddd"><td width="13%"><b>Sign-in for</b></td><td width="25%">Name or mail address</td><td width="25%">Password</td><td>If it asks for a code from the lost phone</td></tr>
<tr valign="top" height="34"><td>Mail</td><td></td><td></td><td>recovery codes:</td></tr>
<tr valign="top" height="34"><td>Google</td><td></td><td></td><td>3 backup codes:</td></tr>
<tr valign="top" height="34"><td>Apple</td><td></td><td></td><td>second phone number, whose:</td></tr>
<tr valign="top" height="34"><td>Cloudflare</td><td></td><td></td><td>recovery codes:</td></tr>
<tr valign="top" height="29"><td>Lapis</td><td></td><td></td><td><span style="display: inline-block; width: 52%">network address:</span>where it stands:</td></tr>
<tr valign="top" height="29"><td>Raspberry Pi</td><td></td><td></td><td><span style="display: inline-block; width: 52%">network address:</span>where it stands:</td></tr>
<tr valign="top" height="29"><td>Mobile company</td><td>phone number to call:</td><td>customer number, PIN:</td><td>number of the lost phone:</td></tr>
</table>
<table width="100%" border="1" cellpadding="2" cellspacing="0" style="font: inherit; line-height: 1.1; border-collapse: collapse; margin: 3pt 0">
<tr valign="top" height="29"><td width="38%"><b>Backup files</b>: folder in Google Drive:</td><td width="34%">Same files elsewhere (device, folder):</td><td>Name of the backup app at Google:</td></tr>
<tr valign="top" height="29"><td>Second copy of this sheet, in a sealed envelope, is held by:</td><td>Their phone number:</td><td>This sheet was last checked on:</td></tr>
</table>
<b style="font-size: 11pt">G. Get the passwords back with nothing but this sheet</b>
<ol style="margin: 1pt 0 0; padding-left: 17pt">
<li>Open the vault's address with <b>/#/recover-2fa</b> behind it. Type mail address, master password and recovery code. If a page about two-step login opens, <i>you are in</i> ("Vaults" shows the passwords): do step 5 of list A and stop. If this fails twice, go on.</li>
<li>You need a PC with 10 GB of free disk and Linux (Debian or Ubuntu). On Windows: right-click Start, open "Terminal (Admin)" or "PowerShell (Admin)", type <b>wsl --install -d Ubuntu</b>, restart, open "Ubuntu" from Start, make up a name and a password.</li>
<li>Open <b>drive.google.com</b> with the Google line. If it asks for the phone: "Try another way", then a backup code (cross it out). From the folder named above, get only the <b>vaultwarden-...tar.age</b> with the latest date. If Google refuses, use the other place.</li>
<li>Open the terminal (on Windows, the Ubuntu window). Type each line, then Enter. Passwords stay invisible. If asked, answer <b>y</b>.
<pre style="font: 8.6pt/1.15 Consolas, 'Courier New', monospace; margin: 0">sudo apt update &amp;&amp; sudo apt install -y git curl xz-utils age sqlite3
curl -L https://nixos.org/nix/install | sh -s -- --daemon</pre></li>
<li>Close the terminal and open a new one. On Windows the last line is <b>cp /mnt/c/Users/*/Downloads/vaultwarden-*.age ~</b><br>If you come back here with another file: first delete the old download, type <b>rm ~/vaultwarden-*.age</b>, then only the last line.
<pre style="font: 8.6pt/1.15 Consolas, 'Courier New', monospace; margin: 0">git clone https://github.com/jpol34/strongbox ~/strongbox
cp ~/Downloads/vaultwarden-*.age ~</pre></li>
<li>Type the recovery key when asked; it stays invisible. If it shows your vault, answer <b>yes</b>. <i>You see "The logins are in ...".</i> If the key does not fit, try the crossed-out one or an older sheet. Only if the first line says "No such file", type <b>git -C ~/strongbox switch lapis-server</b>, then both again.
<pre style="font: 8.6pt/1.15 Consolas, 'Courier New', monospace; margin: 0">cd ~/strongbox/deploy/lapis
bash vaultwarden/restore ~/vaultwarden-*.age ~/.local/share/strongbox-lapis/vaultwarden</pre></li>
<li>Type these two. If step 6 also printed a line that ends in <b>--allow-plain-file</b>, type that one too, and press Ctrl-C after ten seconds.
<pre style="font: 8.6pt/1.15 Consolas, 'Courier New', monospace; margin: 0">bash install.sh shared
bash install.sh vaultwarden</pre></li>
<li>In this PC's browser, open <b>https://localhost:18443/#/recover-2fa</b>. Only here, click past the warning: "Advanced", then "Proceed" or "Continue". Sign in as in step 1. If refused, use the crossed-out password and code. "Vaults" shows the passwords. Leave the terminal open.</li>
</ol>
</div>
