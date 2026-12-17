'use strict';

// Frame kinds, as in BelfryProtocol's StreamFrame. Kinds are only added; receive() ignores any
// it doesn't handle (inputAck, status and later ones).
const Frame = {
  output: 1, input: 2, resize: 3, geometry: 4, exited: 5, role: 6, error: 7, replay: 8, replayEnd: 9, metadata: 10,
  sequencedInput: 11, inputAck: 12, closeInput: 13, status: 14,
};

const $ = (id) => document.getElementById(id);
const utf8 = new TextEncoder();
const fromUtf8 = new TextDecoder();

const b64u = {
  encode(buffer) {
    const bytes = new Uint8Array(buffer);
    let text = '';
    for (const byte of bytes) text += String.fromCharCode(byte);
    return btoa(text).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
  },
  decode(text) {
    const base64 = text.replace(/-/g, '+').replace(/_/g, '/');
    const raw = atob(base64 + '='.repeat((4 - base64.length % 4) % 4));
    return Uint8Array.from(raw, (c) => c.charCodeAt(0));
  },
};

// Limit refusals (429/503) carry details; say what to do about them.
function describeError(data, response) {
  const message = data.error || response.statusText;
  if (data.scope && data.limit !== undefined) {
    const what = { device: 'running terminals', agent: 'running agent terminals', server: 'running terminals on this Mac' }[data.scope] || 'running terminals';
    return `${message}: ${data.active} of ${data.limit} ${what}. End or forget one first.`;
  }
  if (data.retryAfterSeconds !== undefined) return `${message}: try again in ${data.retryAfterSeconds} s.`;
  if (response.status === 503) return `${message}: end a terminal first.`;
  return message;
}

async function api(path, { method, body } = {}) {
  const init = { method: method || (body !== undefined ? 'POST' : 'GET'), credentials: 'same-origin', headers: {} };
  if (body !== undefined) {
    init.headers['Content-Type'] = 'application/json';
    init.body = JSON.stringify(body);
  }
  const response = await fetch(path, init);
  if (response.status === 204) return null;
  const data = await response.json().catch(() => ({}));
  if (!response.ok) {
    const error = new Error(describeError(data, response));
    error.status = response.status;
    throw error;
  }
  return data;
}

let session = null;
let listTimer = null;
let view = null;

// MARK: - Session and routing

async function refreshSession() {
  session = await api('/api/session');
  $('server').textContent = session.serverName;
  $('owner').textContent = session.owner || 'this Mac';
  $('who').textContent = session.signedIn ? (session.owner || '') : '';
  $('signout').hidden = !session.signedIn;
  $('setup').open = session.passkeyCount === 0;
  $('setup').hidden = !session.setupAvailable && session.passkeyCount > 0;
  if (session.setupCodeApp) $('setup-app').textContent = session.setupCodeApp;
  if (session.setupCodeCommand) $('setup-command').textContent = session.setupCodeCommand;
  $('signin-button').hidden = session.passkeyCount === 0;
}

function show(id) {
  for (const section of ['signin', 'list', 'terminal-view']) $(section).hidden = section !== id;
}

async function route() {
  try {
    await refreshSession();
  } catch (error) {
    show('signin');
    $('signin-error').textContent = error.message;
    return;
  }
  clearInterval(listTimer);
  if (!session.signedIn) {
    closeTerminal();
    show('signin');
    return;
  }
  const match = location.hash.match(/^#\/t\/([^/]+)\/(controller|observer)$/);
  if (match) {
    show('terminal-view');
    if (!view || view.id !== match[1] || view.requestedRole !== match[2]) openTerminal(match[1], match[2]);
  } else {
    closeTerminal();
    show('list');
    await loadTerminals();
    listTimer = setInterval(loadTerminals, 3000);
  }
}

// MARK: - Passkeys

async function signIn() {
  $('signin-error').textContent = '';
  try {
    const options = await api('/api/passkeys/signin/options', { method: 'POST' });
    const credential = await navigator.credentials.get({
      publicKey: {
        challenge: b64u.decode(options.challenge),
        rpId: options.rpId,
        allowCredentials: options.allowCredentials.map((id) => ({ type: 'public-key', id: b64u.decode(id) })),
        userVerification: 'required',
        timeout: 60000,
      },
    });
    const response = credential.response;
    await api('/api/passkeys/signin', {
      body: {
        challengeId: options.challengeId,
        credentialId: b64u.encode(credential.rawId),
        clientDataJSON: b64u.encode(response.clientDataJSON),
        authenticatorData: b64u.encode(response.authenticatorData),
        signature: b64u.encode(response.signature),
      },
    });
    await route();
  } catch (error) {
    $('signin-error').textContent = error.name === 'NotAllowedError' ? 'Sign-in was cancelled.' : error.message;
  }
}

async function addPasskey(setupCode, name, errorElement) {
  errorElement.textContent = '';
  try {
    const options = await api('/api/passkeys/register/options', { body: setupCode ? { setupCode } : {} });
    const credential = await navigator.credentials.create({
      publicKey: {
        challenge: b64u.decode(options.challenge),
        rp: { id: options.rpId, name: options.rpName },
        user: { id: b64u.decode(options.userId), name: options.userName, displayName: options.userName },
        pubKeyCredParams: [{ type: 'public-key', alg: -7 }],
        authenticatorSelection: { residentKey: 'preferred', userVerification: 'required' },
        attestation: 'none',
        excludeCredentials: options.excludeCredentials.map((id) => ({ type: 'public-key', id: b64u.decode(id) })),
        timeout: 60000,
      },
    });
    const response = credential.response;
    await api('/api/passkeys/register', {
      body: {
        challengeId: options.challengeId,
        credentialId: b64u.encode(credential.rawId),
        clientDataJSON: b64u.encode(response.clientDataJSON),
        authenticatorData: b64u.encode(response.getAuthenticatorData()),
        publicKey: b64u.encode(response.getPublicKey()),
        algorithm: response.getPublicKeyAlgorithm(),
        name: name || navigator.platform || 'Passkey',
      },
    });
    await route();
  } catch (error) {
    errorElement.textContent = error.name === 'NotAllowedError' ? 'Passkey creation was cancelled.' : error.message;
  }
}

// MARK: - Terminal list

function since(date) {
  const seconds = Math.max(0, (Date.now() - new Date(date).getTime()) / 1000);
  if (seconds < 60) return 'just now';
  if (seconds < 3600) return `${Math.floor(seconds / 60)} min ago`;
  if (seconds < 86400) return `${Math.floor(seconds / 3600)} h ago`;
  return new Date(date).toLocaleDateString();
}

function button(label, className, action) {
  const element = document.createElement('button');
  element.textContent = label;
  if (className) element.className = className;
  element.addEventListener('click', action);
  return element;
}

// The app that created a terminal: its declared client, else the pairing's device name.
function appName(terminal) {
  if (terminal.client) return terminal.client;
  if (terminal.creator && terminal.creator.type === 'device') return terminal.creator.deviceName;
  if (terminal.creator && terminal.creator.type === 'local') return terminal.creator.client;
  return 'this Mac';
}

function chip(text) {
  const element = document.createElement('span');
  element.className = 'chip';
  element.textContent = text;
  element.title = `Show only terminals tagged ${text}`;
  element.addEventListener('click', () => { $('tag-filter').value = text; loadTerminals(); });
  return element;
}

// Ends every running terminal in `terminals` after one confirm, then reloads the list.
async function endAll(terminals, what) {
  const running = terminals.filter((terminal) => terminal.state.running !== undefined);
  if (running.length === 0) return;
  if (!confirm(`End ${running.length} running terminal${running.length === 1 ? '' : 's'} ${what}?`)) return;
  const failures = [];
  for (const terminal of running) {
    await api(`/api/terminals/${encodeURIComponent(terminal.id)}`, { method: 'DELETE' }).catch((error) => failures.push(error.message));
  }
  $('list-error').textContent = failures.length ? `${failures.length} could not be ended: ${failures[0]}` : '';
  loadTerminals();
}

function terminalRow(terminal) {
  const running = terminal.state.running !== undefined;
  const row = document.createElement('tr');
  const cells = [
    terminal.description || terminal.title,
    terminal.workingDirectory || '',
    running ? 'Running' : `Exited (${terminal.state.exited.code})`,
    [terminal.controller ? 'controlled' : '', terminal.observerCount ? `${terminal.observerCount} watching` : ''].filter(Boolean).join(', ') || '-',
    null,
    since(terminal.createdAt),
  ];
  cells.forEach((text, index) => {
    const cell = document.createElement('td');
    if (index === 4) {
      cell.className = 'tags';
      for (const tag of terminal.tags || []) cell.append(chip(tag));
    } else {
      cell.textContent = text;
    }
    if (index !== 4 && text) cell.title = text;
    if (index === 0 && terminal.description) cell.title = terminal.title;
    if (index === 5) cell.title = new Date(terminal.createdAt).toLocaleString();
    if (index === 1) cell.className = 'path';
    if (index === 2 && running) cell.className = 'state-running';
    row.append(cell);
  });
  const actions = document.createElement('td');
  actions.className = 'actions';
  if (running) {
    actions.append(
      button('Open', 'primary', () => { location.hash = `#/t/${terminal.id}/controller`; }),
      button('Watch', '', () => { location.hash = `#/t/${terminal.id}/observer`; }),
      button('End', 'danger', () => endTerminal(terminal.id)),
    );
  } else {
    actions.append(button('Forget', '', async () => {
      await api(`/api/terminals/${terminal.id}/forget`, { method: 'POST' }).catch((e) => { $('list-error').textContent = e.message; });
      loadTerminals();
    }));
  }
  row.append(actions);
  return row;
}

function groupRow(name, terminals) {
  const row = document.createElement('tr');
  row.className = 'group';
  const cell = document.createElement('td');
  cell.colSpan = 6;
  const title = document.createElement('strong');
  title.textContent = name;
  const count = document.createElement('span');
  count.className = 'muted';
  count.textContent = ` ${terminals.length} terminal${terminals.length === 1 ? '' : 's'}`;
  cell.append(title, count);
  const actions = document.createElement('td');
  actions.className = 'actions';
  if (terminals.some((terminal) => terminal.state.running !== undefined)) {
    actions.append(button('End all', 'danger', () => endAll(terminals, `from ${name}`)));
  }
  row.append(cell, actions);
  return row;
}

function updateTagFilter(terminals) {
  const select = $('tag-filter');
  const chosen = select.value;
  const tags = [...new Set(terminals.flatMap((terminal) => terminal.tags || []))].sort();
  if (chosen && !tags.includes(chosen)) tags.push(chosen);
  const options = [new Option('All tags', '')].concat(tags.map((tag) => new Option(tag, tag)));
  select.replaceChildren(...options);
  select.value = chosen;
  $('tag-actions').hidden = !chosen;
}

async function loadTerminals() {
  let terminals;
  try {
    terminals = await api('/api/terminals');
    $('list-error').textContent = '';
  } catch (error) {
    if (error.status === 401) return route();
    $('list-error').textContent = error.message;
    return;
  }
  updateTagFilter(terminals);
  const tag = $('tag-filter').value;
  const shown = tag ? terminals.filter((terminal) => (terminal.tags || []).includes(tag)) : terminals;
  const groups = new Map();
  for (const terminal of shown) {
    const name = appName(terminal);
    if (!groups.has(name)) groups.set(name, []);
    groups.get(name).push(terminal);
  }
  const body = $('terminals');
  body.replaceChildren();
  $('empty').hidden = shown.length > 0;
  $('empty').textContent = tag ? `No terminals tagged ${tag}.` : 'No terminals. Start one with New terminal.';
  for (const name of [...groups.keys()].sort((a, b) => a.localeCompare(b))) {
    const members = groups.get(name);
    body.append(groupRow(name, members));
    for (const terminal of members) body.append(terminalRow(terminal));
  }
}

async function newTerminal() {
  try {
    const terminal = await api('/api/terminals', { body: { columns: 120, rows: 36, pixelWidth: 0, pixelHeight: 0 } });
    location.hash = `#/t/${terminal.id}/controller`;
  } catch (error) {
    $('list-error').textContent = error.message;
  }
}

async function endTerminal(id) {
  try {
    await api(`/api/terminals/${id}`, { method: 'DELETE' });
  } catch (error) {
    $('list-error').textContent = error.message;
  }
  if (!view) loadTerminals();
}

// MARK: - Terminal view

function setStatus(text) {
  $('term-status').textContent = text;
}

function send(state, kind, payload = new Uint8Array(0)) {
  if (state.ws.readyState !== WebSocket.OPEN) return;
  const frame = new Uint8Array(1 + payload.length);
  frame[0] = kind;
  frame.set(payload, 1);
  state.ws.send(frame);
}

// The server takes messages up to 1 MiB; big pastes go in pieces.
function sendInput(state, bytes) {
  for (let offset = 0; offset < bytes.length; offset += 65536) send(state, Frame.input, bytes.subarray(offset, offset + 65536));
}

function sendResize(state) {
  if (state.role !== 'controller' || state.ended) return;
  const payload = new Uint8Array(8);
  const data = new DataView(payload.buffer);
  data.setUint16(0, state.term.cols);
  data.setUint16(2, state.term.rows);
  send(state, Frame.resize, payload);
}

// A host restarting in place (an update) ends streams with this reason; the terminal survives.
const restartingReason = 'server restarting';
// BelfryCloseCode.permissionsChanged: the caller's permissions changed; reopen and be checked again.
// A 1008 ("sign in first", "signed out") means this session lost access and stays final.
const permissionsChangedCode = 4001;

function openTerminal(id, role, attempt = 0) {
  closeTerminal();
  const element = $('term');
  element.replaceChildren();
  element.className = role;
  const term = new Terminal({
    cursorBlink: true,
    fontFamily: 'ui-monospace, "SF Mono", SFMono-Regular, Menlo, monospace',
    fontSize: 13,
    scrollback: 10000,
    theme: { background: '#000000' },
  });
  const fit = new FitAddon.FitAddon();
  term.loadAddon(fit);
  term.open(element);
  const scheme = location.protocol === 'https:' ? 'wss:' : 'ws:';
  const ws = new WebSocket(`${scheme}//${location.host}/api/stream?terminal=${encodeURIComponent(id)}&role=${role}`);
  ws.binaryType = 'arraybuffer';
  const state = { id, role, requestedRole: role, term, fit, ws, replaying: true, ended: false, resizeTimer: null };
  view = state;
  $('term-title').textContent = id;
  $('take-control').hidden = role === 'controller';
  setStatus(role === 'controller' ? 'Connecting' : 'Watching');

  ws.onmessage = (event) => receive(state, new Uint8Array(event.data));
  ws.onopen = () => { state.opened = true; };
  ws.onclose = (event) => {
    if (view !== state || state.ended) return;
    const next = state.opened ? 1 : attempt + 1;
    if (event.code === permissionsChangedCode) {
      setStatus('Permissions changed; reconnecting');
      setTimeout(() => { if (view === state) openTerminal(id, state.requestedRole, next); }, 250);
      return;
    }
    if (event.reason === restartingReason || (attempt > 0 && !state.opened && attempt < 40)) {
      setStatus('Server restarting; reconnecting');
      setTimeout(() => { if (view === state) openTerminal(id, state.requestedRole, next); }, Math.min(250 * next, 2000));
      return;
    }
    setStatus(event.reason ? `Disconnected: ${event.reason}` : 'Disconnected');
  };
  // While replaying, the terminal answers queries found in old output; those answers are dropped.
  term.onData((data) => { if (!state.replaying && state.role === 'controller') sendInput(state, utf8.encode(data)); });
  term.onBinary((data) => {
    if (state.replaying || state.role !== 'controller') return;
    sendInput(state, Uint8Array.from(data, (c) => c.charCodeAt(0) & 0xff));
  });
  term.onTitleChange((title) => { $('term-title').textContent = title; });
  term.onResize(() => sendResize(state));
  state.onWindowResize = () => {
    clearTimeout(state.resizeTimer);
    state.resizeTimer = setTimeout(() => { if (state.role === 'controller') fit.fit(); }, 80);
  };
  window.addEventListener('resize', state.onWindowResize);
  if (role === 'controller') fit.fit();
  term.focus();
}

function receive(state, frame) {
  if (view !== state || frame.length === 0) return;
  const payload = frame.subarray(1);
  const data = new DataView(payload.buffer, payload.byteOffset, payload.byteLength);
  switch (frame[0]) {
    case Frame.replay:
    case Frame.output:
      state.term.write(payload.slice());
      break;
    case Frame.replayEnd:
      state.term.write('', () => {
        state.replaying = false;
        if (state.role === 'controller') {
          setStatus('Live');
          sendResize(state);
        }
      });
      break;
    case Frame.geometry:
      if (state.role !== 'controller') state.term.resize(data.getUint16(0), data.getUint16(2));
      break;
    case Frame.exited: {
      const code = data.getInt32(0);
      const seconds = Number(data.getBigUint64(4)) / 1000;
      state.ended = true;
      state.term.options.disableStdin = true;
      $('take-control').hidden = true;
      setStatus(`Exited (code ${code}) after ${seconds < 60 ? seconds.toFixed(1) + ' s' : Math.round(seconds / 60) + ' min'}`);
      break;
    }
    case Frame.role:
      state.role = fromUtf8.decode(payload);
      $('take-control').hidden = state.role === 'controller';
      $('term').className = state.role;
      setStatus(state.role === 'controller' ? 'Live' : 'Controlled from another window');
      break;
    case Frame.error:
      setStatus(fromUtf8.decode(payload));
      break;
    case Frame.metadata: {
      const metadata = JSON.parse(fromUtf8.decode(payload));
      if (metadata.title) $('term-title').textContent = metadata.title;
      break;
    }
  }
}

function closeTerminal() {
  if (!view) return;
  const state = view;
  view = null;
  window.removeEventListener('resize', state.onWindowResize);
  state.ws.close();
  state.term.dispose();
}

// MARK: - Wiring

document.addEventListener('DOMContentLoaded', () => {
  $('signin-button').addEventListener('click', signIn);
  $('setup-form').addEventListener('submit', (event) => {
    event.preventDefault();
    addPasskey($('setup-code').value, $('passkey-name').value, $('signin-error'));
  });
  $('add-passkey').addEventListener('click', () => addPasskey(null, prompt('Name for the new passkey', 'Passkey') || '', $('list-error')));
  $('new-terminal').addEventListener('click', newTerminal);
  $('tag-filter').addEventListener('change', loadTerminals);
  $('end-tagged').addEventListener('click', async () => {
    const tag = $('tag-filter').value;
    if (!tag) return;
    try {
      const terminals = await api('/api/terminals');
      await endAll(terminals.filter((terminal) => (terminal.tags || []).includes(tag)), `tagged ${tag}`);
    } catch (error) {
      $('list-error').textContent = error.message;
    }
  });
  $('signout').addEventListener('click', async () => {
    await api('/api/signout', { method: 'POST' }).catch(() => {});
    location.hash = '#/';
    route();
  });
  $('take-control').addEventListener('click', () => {
    if (!view) return;
    if (location.hash.endsWith('/controller')) openTerminal(view.id, 'controller');
    else location.hash = `#/t/${view.id}/controller`;
  });
  $('end-terminal').addEventListener('click', () => { if (view) endTerminal(view.id); });
  window.addEventListener('hashchange', route);
  route();
});
