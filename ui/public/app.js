let secrets = [];
const REVEAL_TIMEOUT_MS = 15000;
const TOKEN_STORAGE_KEY = 'strongbox.token';
const NOT_RUNNING = "Strongbox's page is not running. Run strongbox serve start.";
const STILL_RUNNING = 'A change is still running. Try again in a moment.';
const SEVERAL_LINES = 'Use `strongbox set NAME -` for a value with several lines.';

function token() {
  return document.getElementById('token').value.trim();
}

// Returns the body of the server's answer. Throws an error with the text to show, and the status if there was an answer.
async function callServer(action, body = {}) {
  let res, text;
  try {
    res = await fetch(`/api/page/${action}`, {
      method: 'POST',
      // Encoded, because fetch itself fails on a header with letters outside Latin-1.
      headers: { Authorization: `Bearer ${encodeURI(token())}`, 'Content-Type': 'application/json' },
      body: JSON.stringify(body),
      cache: 'no-store'
    });
    text = await res.text();
  } catch {
    throw new Error(NOT_RUNNING);
  }

  let data = null;
  try { data = JSON.parse(text); } catch { /* not this server's own answer */ }
  if (!res.ok || !data) {
    throw Object.assign(new Error(data?.error || `the server answered with status ${res.status}`), { status: res.status });
  }
  return data;
}

async function load() {
  const btn = document.getElementById('load');
  const status = document.getElementById('load-status');
  btn.disabled = true;
  status.classList.remove('error');
  status.textContent = 'Loading…';

  try {
    const data = await callServer('list');
    localStorage.setItem(TOKEN_STORAGE_KEY, token());
    secrets = data.secrets;
    const warning = document.getElementById('warning');
    warning.textContent = data.warning || '';
    warning.hidden = !data.warning;
    render();
    status.textContent = `loaded ${secrets.length} secrets`;
  } catch (err) {
    if (err.status === 401) localStorage.removeItem(TOKEN_STORAGE_KEY);
    status.classList.add('error');
    status.textContent = `Error: ${err.message}`;
    // The status is inside the settings, which are closed when the page loads by itself.
    document.querySelector('.popover-menu').open = true;
  } finally {
    btn.disabled = false;
  }
}

function splitName(name) {
  const at = name.indexOf('::');
  return at < 0 ? [name, ''] : [name.slice(0, at), name.slice(at + 2)];
}

function addText(parent, tag, className, text) {
  const el = document.createElement(tag);
  el.className = className;
  el.textContent = text;
  parent.append(el);
  return el;
}

function addMark(parent, text) {
  parent.append(' ');
  addText(parent, 'span', 'badge badge-warn', `⚠ ${text}`);
}

function addTargets(cell, targets, projectsByTarget) {
  targets.forEach((t, i) => {
    if (i > 0) cell.append('; ');
    const shown = projectsByTarget.get(t.name.toLowerCase()).size > 1 ? `${t.name} (${t.project})` : t.name;
    const target = addText(cell, 'span', 'target', shown);
    target.title = `${t.name} (${t.project})`;
    if (t.outOfDate) addMark(target, 'out of date');
    if (t.mayHold) addMark(target, 'may hold');
    if (t.unknown) addMark(target, 'contents unknown');
  });
}

function render() {
  const q = document.getElementById('search').value.toLowerCase();
  const rows = document.getElementById('rows');
  const empty = document.getElementById('empty');
  rows.replaceChildren();

  const filtered = secrets.filter(s => s.name.toLowerCase().includes(q));
  empty.hidden = filtered.length > 0;
  if (filtered.length === 0) {
    empty.textContent = secrets.length === 0
      ? 'No secrets loaded. Open ⚙ Settings, paste your token, and click Reload.'
      : `No secrets match "${q}".`;
  }

  const projectsByTarget = new Map();
  secrets.flatMap(s => s.targets).forEach(t => {
    const key = t.name.toLowerCase();
    projectsByTarget.set(key, (projectsByTarget.get(key) || new Set()).add(t.project));
  });

  filtered.forEach(s => {
    const tr = document.getElementById('row').content.firstElementChild.cloneNode(true);
    const [name, sentTo, purpose, changed] = tr.cells;
    const [shortName, project] = splitName(s.name);

    name.title = s.name;
    name.textContent = shortName;
    if (project) addText(name, 'div', 'name-project', project);
    if (s.damaged) addMark(addText(name, 'div', '', ''), 'damaged');
    if (s.blocked) addMark(addText(name, 'div', '', ''), 'cannot be opened');
    addTargets(sentTo, s.targets, projectsByTarget);
    purpose.title = purpose.textContent = s.purpose || '';
    changed.textContent = s.changed ? new Date(s.changed).toLocaleDateString() : '-';

    const reveal = tr.querySelector('.reveal');
    reveal.setAttribute('aria-label', `Reveal ${s.name}`);
    reveal.addEventListener('click', () => openRevealModal(s.name));
    const edit = tr.querySelector('.edit');
    edit.setAttribute('aria-label', `Edit ${s.name}`);
    edit.addEventListener('click', () => openModal('edit', s));
    rows.append(tr);
  });
}

let revealTimer = null;
// Counts openings and closings, so that a late answer never shows in the reveal of another secret.
let revealTurn = 0;

function endReveal() {
  revealTurn++;
  clearTimeout(revealTimer);
  document.getElementById('reveal-value').textContent = '';
  document.getElementById('reveal-status').textContent = '';
}

function closeRevealModal() {
  document.getElementById('reveal-modal').close();
}

async function openRevealModal(name) {
  endReveal();
  const turn = revealTurn;
  const valueEl = document.getElementById('reveal-value');
  const copyBtn = document.getElementById('reveal-copy');
  document.getElementById('reveal-title').textContent = name;
  valueEl.textContent = 'Loading…';
  copyBtn.disabled = true;
  copyBtn.onclick = () => copySecret(name);
  document.getElementById('reveal-modal').showModal();

  try {
    const data = await callServer('reveal', { name });
    if (turn !== revealTurn) return;
    valueEl.textContent = data.value;
    copyBtn.disabled = false;
    revealTimer = setTimeout(closeRevealModal, REVEAL_TIMEOUT_MS);
  } catch (err) {
    if (turn === revealTurn) valueEl.textContent = `(error: ${err.message})`;
  }
}

async function copySecret(name) {
  const turn = revealTurn;
  const status = document.getElementById('reveal-status');
  status.textContent = '';
  try {
    await callServer('copy', { name });
  } catch (err) {
    if (turn === revealTurn) status.textContent = `Error: ${err.message}`;
  }
}

// The secret being edited, or null while adding one.
let modalSecret = null;
let modalTurn = 0;
let changing = false;
let ownerTyped = false;
// What the note fields held when the form opened. They drop line breaks, so this can differ from the stored note.
let notesAtOpen = {};

function resetDeleteButton() {
  const del = document.getElementById('modal-delete');
  del.textContent = 'Delete';
  del.dataset.confirming = 'false';
}

function showModalStatus(text, isError) {
  const status = document.getElementById('modal-status');
  status.classList.toggle('error', isError);
  status.textContent = text;
}

function readNotes() {
  return { purpose: document.getElementById('modal-purpose').value, owner: document.getElementById('modal-owner').value };
}

function fillOwner() {
  if (modalSecret || ownerTyped) return;
  const [name] = splitName(document.getElementById('modal-name').value.trim());
  document.getElementById('modal-owner').value = name.includes('.') ? name.split('.')[0] : '';
}

function openModal(mode, secret) {
  modalSecret = secret;
  modalTurn++;
  ownerTyped = false;
  const nameField = document.getElementById('modal-name');
  const valueField = document.getElementById('modal-value');
  document.getElementById('modal-title').textContent = mode === 'edit' ? 'Update secret' : 'Add secret';
  showModalStatus('', false);
  valueField.value = '';
  valueField.placeholder = mode === 'edit' ? 'leave blank to keep existing value' : 'value';
  resetDeleteButton();
  document.getElementById('modal-delete').hidden = mode !== 'edit';

  nameField.value = mode === 'edit' ? secret.name : document.getElementById('search').value.trim();
  nameField.readOnly = mode === 'edit';
  document.getElementById('modal-purpose').value = secret?.purpose || '';
  document.getElementById('modal-owner').value = secret?.owner || '';
  fillOwner();
  notesAtOpen = readNotes();

  document.getElementById('secret-modal').showModal();
}

function closeModal() {
  document.getElementById('secret-modal').close();
}

// Runs one change at a time, then loads the list again and closes the form it came from.
async function changeSecret(action, body, done) {
  if (changing) {
    resetDeleteButton();
    showModalStatus(STILL_RUNNING, true);
    return;
  }
  changing = true;
  const turn = modalTurn;
  try {
    const data = await callServer(action, body);
    if (turn === modalTurn) showModalStatus(done(data), false);
    await load();
    if (turn === modalTurn) closeModal();
  } catch (err) {
    if (turn === modalTurn) showModalStatus(`Error: ${err.message}`, true);
  } finally {
    changing = false;
    if (turn === modalTurn) resetDeleteButton();
    else if (document.getElementById('modal-status').textContent === STILL_RUNNING) showModalStatus('', false);
  }
}

async function deleteModal() {
  const deleteBtn = document.getElementById('modal-delete');
  if (deleteBtn.dataset.confirming !== 'true') {
    deleteBtn.dataset.confirming = 'true';
    deleteBtn.textContent = 'Confirm delete?';
    return;
  }
  await changeSecret('remove', { name: modalSecret.name }, () => '');
}

async function saveModal() {
  const value = document.getElementById('modal-value').value;
  const { purpose, owner } = readNotes();
  const body = modalSecret
    // A note that was not touched is left out, so that saving keeps what another program wrote since the list was loaded.
    ? {
        name: modalSecret.name,
        mode: 'edit',
        purpose: purpose === notesAtOpen.purpose ? null : purpose,
        owner: owner === notesAtOpen.owner ? null : owner
      }
    : { name: document.getElementById('modal-name').value.trim(), mode: 'add', purpose, owner };
  await changeSecret('save', { ...body, value: value || null }, data => `Saved ${data.name}`);
}

function refuseSeveralLines(e, data) {
  if (!/[\r\n]/.test(data.getData('text'))) return;
  e.preventDefault();
  showModalStatus(SEVERAL_LINES, true);
}

document.getElementById('load').addEventListener('click', load);
document.getElementById('search').addEventListener('input', render);
document.getElementById('add-open').addEventListener('click', () => openModal('add', null));
document.getElementById('modal-submit').addEventListener('click', saveModal);
document.getElementById('modal-cancel').addEventListener('click', closeModal);
document.getElementById('modal-delete').addEventListener('click', deleteModal);
document.getElementById('modal-name').addEventListener('input', fillOwner);
document.getElementById('modal-owner').addEventListener('input', () => { ownerTyped = true; });
// The field itself would drop the line breaks and keep a changed value.
document.getElementById('modal-value').addEventListener('paste', (e) => refuseSeveralLines(e, e.clipboardData));
document.getElementById('modal-value').addEventListener('drop', (e) => refuseSeveralLines(e, e.dataTransfer));

document.getElementById('secret-modal').addEventListener('click', (e) => {
  if (e.target === e.currentTarget) closeModal();
});

// Every way out ends here, Escape included, so that a closed form holds no typed value.
document.getElementById('secret-modal').addEventListener('close', () => {
  document.getElementById('modal-value').value = '';
});

document.getElementById('reveal-close').addEventListener('click', closeRevealModal);
document.getElementById('reveal-modal').addEventListener('click', (e) => {
  if (e.target === e.currentTarget) closeRevealModal();
});
// Escape closes the dialog by itself, so the clearing is here.
document.getElementById('reveal-modal').addEventListener('close', endReveal);

document.querySelectorAll('.popover-menu').forEach(menu => {
  document.addEventListener('click', (e) => {
    if (menu.open && !menu.contains(e.target)) {
      menu.open = false;
    }
  });
  // On the document, because the Reload button loses the focus while it is off.
  document.addEventListener('keydown', (e) => {
    if (e.key === 'Escape' && menu.open) {
      menu.open = false;
      menu.querySelector('summary').focus();
    }
  });
});

render();

const savedToken = localStorage.getItem(TOKEN_STORAGE_KEY);
if (savedToken) {
  document.getElementById('token').value = savedToken;
  load();
}
