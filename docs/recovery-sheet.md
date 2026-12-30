<!doctype html>
<!-- To print: copy this file to a name that ends in .html, open the copy in Chrome or Edge, and print it on
both sides of one Letter page at 100 %, without headers and footers. It is filled in by hand, never on a computer.
The styles are in the tags because GitHub shows a style block as text. No line is empty, so that Markdown leaves the HTML alone. -->
<div style="font: 9.3pt/1.24 Arial, sans-serif; color: #000">
<table width="100%" cellpadding="0" cellspacing="0" style="font: inherit; line-height: inherit"><tr>
<td><b style="font-size: 16pt">Recovery sheet: how to get the passwords back</b></td>
<td align="right">belongs to: ______________________</td></tr></table>
<p style="margin: 3pt 0 4pt"><b>Go one step at a time.</b> The passwords are in <b>the vault</b>; its app is called Bitwarden. The vault runs on <b>the Lapis</b>, a small computer at the owner's home, and encrypted copies of it (backups) lie elsewhere. What you need to type is written by hand on side 2. <b>The repo</b> is the page github.com/jpol34/strongbox, with all programs and instructions.</p>
<table width="100%" border="1" cellpadding="3" cellspacing="0" style="font: inherit; line-height: inherit; border-collapse: collapse; margin: 0 0 5pt">
<tr><td colspan="4" style="background: #ddd"><b style="font-size: 12pt">What happened?</b> Find your line, then do only that list, from its step 1.</td></tr>
<tr><td width="43%">The phone is lost or stolen</td><td width="7%" align="center"><b>A</b></td><td width="43%">The master password is forgotten</td><td align="center"><b>E</b></td></tr>
<tr><td>The PC is lost or stolen</td><td align="center"><b>B</b></td><td>The sync server is lost</td><td align="center"><b>F</b></td></tr>
<tr><td>The Lapis is broken, reset or does not answer</td><td align="center"><b>C</b></td><td rowspan="2">Everything is gone, or you help the owner and have none of their devices</td><td rowspan="2" align="center"><b>G</b><br>side 2</td></tr>
<tr><td>The Lapis was stolen</td><td align="center"><b>D</b></td></tr>
</table>
<b style="font-size: 11pt">A. The phone is lost or stolen</b>
<ol style="margin: 1pt 0 5pt; padding-left: 17pt">
<li>On any computer, open <b>icloud.com/find</b>. Sign in with the Apple line of side 2. Choose the phone and mark it as lost. <i>You see that it is locked or waits to be.</i> No code from the phone is needed for this page.</li>
<li>Call the mobile company (side 2). Ask them to block the old SIM card and to give you a new one with the same number. <i>Codes sent by text message then reach you again.</i></li>
<li>On the new phone, sign in with the Apple line. The code comes to the same number, or to the second number on side 2.</li>
<li>On a computer, open the vault's address with <b>/#/recover-2fa</b> typed behind it. Type the mail address, the master password and the vault's recovery code. <i>You see the list of passwords.</i> The code from the lost phone is no longer asked for.</li>
<li>There, under Settings, Security: turn two-step login on again with the new phone. Write the new recovery code on both sheets and cross out the old one, because it works only once. If the phone was stolen, also change the master password.</li>
<li>On the phone, install the app <b>Bitwarden</b>. As server choose "self-hosted" and type the vault's address. Sign in. <i>You see the passwords.</i></li>
</ol>
<b style="font-size: 11pt">B. The PC is lost or stolen</b>
<ol style="margin: 1pt 0 5pt; padding-left: 17pt">
<li>The phone still has every password. On the new PC, open the vault's address and sign in. <i>You see the passwords.</i></li>
<li>If the PC was stolen: in the vault, under Settings, My account, choose "Deauthorize sessions", then change the master password. Write it on both sheets. Then change the passwords of mail, bank, Apple and Google.</li>
<li>The PC also held <b>project secrets</b>, the keys that the owner's own programs use. If it was stolen, take it off the sync first (<b>docs/SYNC-API.md</b> of the repo; it takes the owner key of side 2), then change each of them.</li>
<li>To put them on the new PC, follow <b>README.md</b> of the same repo. This is the owner's work and can wait.</li>
</ol>
<b style="font-size: 11pt">C. The Lapis is broken, reset or does not answer</b>
<ol style="margin: 1pt 0 5pt; padding-left: 17pt">
<li>Do not sign out on the phone or the PC. Both keep a copy of the passwords that opens without the Lapis. New passwords wait.</li>
<li>Pull the Lapis's plug, put it back, wait 10 minutes, and open the vault's address. <i>If you see the sign-in page, you are done.</i></li>
<li>If the Lapis runs but the vault does not start after an update of its firmware or a change of "Secure Boot": the keys sealed to its hardware no longer open. No password is lost. <b>deploy/lapis/README.md</b> of the repo says how to seal new ones.</li>
<li>If it is broken or was reset, the same file says how to set it up again. If you need passwords sooner, do list <b>G</b> on a PC.</li>
</ol>
<b style="font-size: 11pt">D. The Lapis was stolen</b> (from any other device, in this order)
<ol style="margin: 1pt 0 5pt; padding-left: 17pt">
<li>Sign in at <b>dash.cloudflare.com</b>. Under Zero Trust, Networks, delete the tunnel, which is the Lapis's way to the internet. Make a new one for step 6. <i>The vault's address no longer opens.</i></li>
<li>Open <b>myaccount.google.com/connections</b>. Remove the app that saves the backups (name on side 2). The files stay.</li>
<li>Sign in on the Raspberry Pi (side 2). Type <b>nano ~/.ssh/authorized_keys</b>, delete the line that names the Lapis, press Ctrl-O, Enter, Ctrl-X.</li>
<li>Change the passwords of <b>mail, bank, Apple and Google</b> first, then of every login. Read the old ones on the phone. Write the new ones on paper until step 6 is done.</li>
<li>Change every project secret (what that is: B3). On the PC, <b>strongbox list</b> shows their names.</li>
<li>Set up a new Lapis with <b>deploy/lapis/README.md</b> of the repo. Make a new sync vault: first run <b>strongbox sync leave</b> on each device. Then change the vault's master password and recovery code, and fill in new sheets.</li>
</ol>
<b style="font-size: 11pt">E. The master password is forgotten</b>
<ol style="margin: 1pt 0 5pt; padding-left: 17pt">
<li>It is on side 2. Type it exactly, with its blanks and capitals. If it fails, compare it with the second sheet.</li>
<li>If no sheet has it: nobody can reset it, and the backups need it too. Where a face or finger still opens the app, do not sign out. Copy the passwords to paper, mail first. For the rest, use "Forgot password" at each website.</li>
</ol>
<b style="font-size: 11pt">F. The sync server is lost</b> (it keeps the project secrets equal on all devices)
<ol style="margin: 1pt 0 0; padding-left: 17pt">
<li>No password is lost, each device still has all project secrets, and it can wait. <b>server/README.md</b> of the repo says what to do.</li>
</ol>
</div>
<div style="font: 9.3pt/1.24 Arial, sans-serif; color: #000; break-before: page">
<p style="margin: 0 0 4pt"><b style="font-size: 13pt">Written by hand</b> &nbsp; Whoever holds this side can open everything: no photo, no scan. <b>Type something from it only where a step says so.</b> Fill in every line, also what is in the vault or on the phone, because this sheet has to work without both.</p>
<table width="100%" border="1" cellpadding="2" cellspacing="0" style="font: inherit; line-height: 1.1; border-collapse: collapse">
<tr valign="top" height="29"><td width="50%">Vault's address: https://</td><td>Vault's mail address:</td></tr>
</table>
<table width="100%" border="1" cellpadding="2" cellspacing="0" style="font: inherit; line-height: 1.1; border-collapse: collapse; margin-top: -1px">
<tr height="34"><td width="20%"><b>Master password</b><br>(blanks, capitals exactly)</td><td colspan="8"></td></tr>
<tr height="31"><td width="20%">Vault's recovery code<br>(32 characters)</td><td width="10%"></td><td width="10%"></td><td width="10%"></td><td width="10%"></td><td width="10%"></td><td width="10%"></td><td width="10%"></td><td width="10%"></td></tr>
</table>
<table width="100%" cellpadding="0" cellspacing="0" style="font: inherit; line-height: 1.1; margin: 5pt 0"><tr valign="top"><td width="50%" style="padding-right: 5pt">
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
<tr valign="top" height="29"><td>Lapis</td><td></td><td></td><td>where it stands:</td></tr>
<tr valign="top" height="29"><td>Raspberry Pi</td><td></td><td></td><td>where it stands:</td></tr>
<tr valign="top" height="29"><td>Mobile company</td><td>phone number to call:</td><td>customer number, PIN:</td><td>number of the lost phone:</td></tr>
</table>
<table width="100%" border="1" cellpadding="2" cellspacing="0" style="font: inherit; line-height: 1.1; border-collapse: collapse; margin: 5pt 0">
<tr valign="top" height="29"><td width="38%"><b>Backup files</b>: folder in Google Drive:</td><td width="34%">Same files elsewhere (device, folder):</td><td>Name of the backup app at Google:</td></tr>
<tr valign="top" height="29"><td>Second copy of this sheet, in a sealed envelope, is held by:</td><td>Their phone number:</td><td>This sheet was last checked on:</td></tr>
</table>
<b style="font-size: 11pt">G. Get the passwords back with nothing but this sheet</b>
<ol style="margin: 1pt 0 0; padding-left: 17pt">
<li>In any browser, open the vault's address with <b>/#/recover-2fa</b> typed behind it. Type the vault's mail address, master password and recovery code. <i>If you see the passwords, do step 5 of list A and you are done.</i> If the page does not open, go on.</li>
<li>You need a PC with internet, 10 GB of free disk and Debian or Ubuntu (two kinds of Linux). On Windows: right-click Start, open "Terminal (Admin)", type <b>wsl --install -d Ubuntu</b>, restart, open "Ubuntu" from Start, and make up a name and a password for it.</li>
<li>Open <b>drive.google.com</b> with the Google line. If it asks for the phone: "Try another way", then a backup code. In the folder named above, download the file <b>vaultwarden-...tar.age</b> with the latest date in its name, and only that one.</li>
<li>Open the terminal (on Windows, the Ubuntu window). Type each line, then Enter. Passwords stay invisible. If asked, answer <b>y</b>.
<pre style="font: 8.6pt/1.25 Consolas, 'Courier New', monospace; margin: 1pt 0">sudo apt update &amp;&amp; sudo apt install -y git curl xz-utils age sqlite3
curl -L https://nixos.org/nix/install | sh -s -- --daemon</pre></li>
<li>Close the terminal and open a new one. On Windows the last line is <b>cp /mnt/c/Users/*/Downloads/vaultwarden-*.age ~</b>
<pre style="font: 8.6pt/1.25 Consolas, 'Courier New', monospace; margin: 1pt 0">git clone https://github.com/jpol34/strongbox ~/strongbox
cp ~/Downloads/vaultwarden-*.age ~</pre></li>
<li>Type the recovery key when asked; it stays invisible. If it shows your vault, answer <b>yes</b>. <i>You see "The logins are in ...".</i> Only if the first line says "No such file", type <b>git -C ~/strongbox switch lapis-server</b>, then both again.
<pre style="font: 8.6pt/1.25 Consolas, 'Courier New', monospace; margin: 1pt 0">cd ~/strongbox/deploy/lapis
bash vaultwarden/restore ~/vaultwarden-*.age ~/.local/share/strongbox-lapis/vaultwarden</pre></li>
<li>Type these two. If step 6 also printed a line that ends in <b>--allow-plain-file</b>, type that one too, and press Ctrl-C after ten seconds.
<pre style="font: 8.6pt/1.25 Consolas, 'Courier New', monospace; margin: 1pt 0">bash install.sh shared
bash install.sh vaultwarden</pre></li>
<li>In the browser of this PC, open <b>https://localhost:18443/#/recover-2fa</b>. It warns about the certificate. Here, and only here, that is right: "Advanced", then "Proceed". Sign in as in step 1. <i>You see the passwords.</i> Leave the terminal open meanwhile.</li>
</ol>
</div>
