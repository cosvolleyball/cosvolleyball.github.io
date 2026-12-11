import { browserToken, openConnection, watch } from "./connection.mjs";

const $ = id => document.getElementById(id);
const mode = document.body.dataset.mode;
const organizer = mode === 'organizer';
const display = mode === 'display';
const client = openConnection(organizer);
// Public reads and unrelated actions continue to use the anonymous client.
const queueAuth = !organizer && !display ? openConnection(true, false) : null;
const token = display ? null : browserToken();
const out = $('pickup-content');
const dialog = $('pickup-dialog');
const esc = value => String(value ?? '').replace(/[&<>"']/g, c =>
  ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' })[c]);
const params = (p_mode, p_search = '', p_offset = 0, p_team = null) =>
  ({ p_mode, p_search, p_offset, p_team });
const disabled = value => value ? ' disabled' : '';
const primaryActions = new Set(['request_profile', 'join', 'next', 'start', 'reopen', 'resume', 'create_profile', 'approve_direct']);
const action = (name, label, id = '', extra = '', unavailable = false, icon = '') =>
  '<button type="button" class="button' + (primaryActions.has(name) ? '' : ' secondary') +
  (icon ? ' pickup-icon-button' : '') + '" data-action="' + esc(name) + '" data-id="' + esc(id) +
  '" data-extra="' + esc(extra) + '"' + disabled(unavailable) +
  (icon ? ' aria-label="' + esc(label) + '" title="' + esc(label) + '"><span aria-hidden="true">' + esc(icon) + '</span>' :
    '>' + esc(label)) + '</button>';
const pin = (name = 'pin', label = 'Four-digit PIN') =>
  '<label>' + esc(label) + '<input type="password" name="' + esc(name) +
  '" inputmode="numeric" pattern="[0-9]{4}" minlength="4" maxlength="4" autocomplete="off" required></label>';
const profileFields = (person = {}, withPin = false) => [
  ['first', 'First name', person.first_name, true], ['last', 'Last name (optional)', person.last_name, false],
  ['nickname', 'Nickname (optional)', person.nickname, false]
].map(([field, label, value, required]) => '<label>' + label + '<input name="' + field +
  '" value="' + esc(value) + '" maxlength="60"' + (required ? ' required' : '') + '></label>').join('') +
  (withPin ? pin('pin', 'Personal PIN') + pin('confirm_pin', 'Confirm personal PIN') : '');
const searchBox = id => '<label class="pickup-search">Search by name or nickname<input type="search" id="' +
  id + '" maxlength="120" autocomplete="off"></label>';
const teamLabel = n => 'Team ' + n;
const signupModes = ['join', 'sub', 'sub_override'];
const sharedPinActions = ['next', 'previous'];
const revisionActions = ['end', 'next', 'previous', 'skip', 'remove_team', 'reorder'];
const readArgs = (p_offset = 0) => ({ p_browser: token, p_offset, p_display: display });

let snapshot = null;
let readError = false;
let view = !organizer && location.hash === '#mine' ? 'mine' : 'queue';
let offset = 0;
let mineOffset = 0;
let myRows = null;
let requestInFlight = false;
let queuedRefresh = false;
let authVersion = 0;
let queueAuthVersion = 0;
let signedIn = false;
let initialized = !organizer;
let pageSearch = '';
let pageOffset = 0;
let directory = new Map();
let lastDirectory = '';
let directoryRead = '';
let directoryInFlight = '';
let lastSessionControls = '';
let form = null;
let signupDraft = null;
let dialogVersion = 0;
let pageVersion = 0;
let pending = false;
let directApproval = null;
let timer;

function notice(id, text, error = false) {
  const el = $(id);
  if (!el) return;
  el.hidden = !text;
  el.textContent = text;
  el.dataset.error = String(error);
}

async function rpc(name, args, connection = client) {
  const { data, error, status } = await connection.rpc('pickup_' + name, args);
  if (error) throw Object.assign(error, { status });
  return data;
}

async function verifiedQueueOrganizer() {
  const version = queueAuthVersion;
  try {
    const { data, error } = await queueAuth.auth.getSession();
    const userId = data?.session?.user?.id;
    if (error || !userId || version !== queueAuthVersion) return null;
    // The same RLS-protected membership check is used by the COS organizer dashboard.
    const membership = await queueAuth.from('organizers').select('user_id').eq('user_id', userId).maybeSingle();
    return !membership.error && membership.data?.user_id === userId && version === queueAuthVersion ? userId : null;
  } catch {
    return null;
  }
}

function bindQueueAuth() {
  if (!queueAuth) return;
  let userId = null;
  queueAuth.auth.onAuthStateChange((event, session) => {
    const previous = userId;
    userId = session?.user?.id ?? null;
    if (event === 'INITIAL_SESSION' || (previous === userId && event !== 'SIGNED_OUT')) return;
    queueAuthVersion++;
    if (form?.queueOrganizer && !pending && dialog.open) requireSharedPin(form);
  });
}

function requireSharedPin(current, message = 'Organizer access could not be verified. Enter the shared Open Gym PIN.') {
  current.queueOrganizer = null;
  if (current.attempt || current.blocked) {
    // An earlier submission may have succeeded. Require a fresh look at the queue.
    current.blocked = true;
    $('submit-action').disabled = true;
    notice('form-message', 'Organizer access changed. Close this dialog and review the current queue.', true);
    void refresh();
    return;
  }
  renderDialog();
  $('fields').querySelector('[name="pin"]')?.focus();
  notice('form-message', message, true);
  reviewDialog();
}

function actionFailure(error, retrying) {
  if (error.code === 'P0001' && error.message) return { message: error.message, rejected: true };
  if (error.status === 429) {
    return { message: 'Open Gym is receiving too many requests. Wait a moment and try again.' };
  }
  if (error.status === 408 || error.status >= 500) {
    return { message: 'Open Gym could not confirm this request. Try again here to safely retry.' };
  }
  // An HTTP rejection alone does not resolve an earlier attempt with a lost response.
  if (error.status === 401 || error.status === 403) {
    return { message: 'Open Gym denied this request. Check your access and try again.', rejected: !retrying };
  }
  if (error.status >= 400 && error.status < 500) {
    return { message: 'Open Gym rejected this request. Try again or contact an organizer.', rejected: !retrying };
  }
  return null;
}

function bindAuth() {
  if (!organizer) return;
  client.auth.onAuthStateChange((event, session) => {
    const nextUser = session?.user?.id ?? null;
    if (initialized && event === 'TOKEN_REFRESHED' && nextUser === signedIn) return;
    if (initialized && nextUser === signedIn) return;
    initialized = true;
    signedIn = nextUser;
    authVersion++;
    pageVersion++;
    offset = pageOffset = 0;
    snapshot = null;
    directory.clear();
    directApproval = null;
    lastDirectory = directoryRead = directoryInFlight = '';
    clearStatus();
    if (dialog?.open) dialog.close();
    render();
    setTimeout(refresh, 0);
  });
}

async function refresh() {
  if (!client || !initialized || (organizer && !signedIn)) return;
  if (requestInFlight) {
    queuedRefresh = true;
    return;
  }
  requestInFlight = true;
  const auth = authVersion;
  const start = offset;
  const currentView = view;
  const ownedStart = mineOffset;
  try {
    const next = await rpc('read', readArgs(start));
    if (auth !== authVersion || start !== offset || currentView !== view || ownedStart !== mineOffset) return;
    if (next.session?.id !== snapshot?.session?.id && (offset || mineOffset)) {
      offset = mineOffset = 0;
      queuedRefresh = true;
      return;
    }
    if (offset && !next.teams.length) {
      offset = Math.max(0, offset - 20);
      queuedRefresh = true;
      return;
    }
    let owned = null;
    if (view === 'mine') {
      owned = next.session ? await rpc('owned', { p_browser: token, p_offset: ownedStart }) : { rows: [] };
      if (auth !== authVersion || currentView !== view || ownedStart !== mineOffset) return;
      if (next.session && (owned.session !== next.session.id || owned.revision !== next.session.revision)) {
        queuedRefresh = true;
        return;
      }
      if (mineOffset && !owned.rows.length) {
        mineOffset = Math.max(0, mineOffset - 20);
        queuedRefresh = true;
        return;
      }
    }
    const changed = JSON.stringify(snapshot) !== JSON.stringify(next) ||
      JSON.stringify(myRows) !== JSON.stringify(owned?.rows ?? null) || readError;
    readError = false;
    snapshot = next;
    myRows = owned?.rows ?? null;
    if (changed) render();
    reviewDialog();
    if (['players', 'requests'].includes(view) && !document.hidden && $('directory-results')) void refreshDirectory();
  } catch {
    if (auth === authVersion) {
      readError = true;
      render();
    }
  } finally {
    requestInFlight = false;
    if (queuedRefresh) {
      queuedRefresh = false;
      void refresh();
    }
  }
}

function status() {
  const s = snapshot?.session;
  const status = $('session-status');
  let state = 'idle', label = 'No active session';
  if (!client) label = 'Preview connection unavailable';
  else if (organizer && !initialized) label = 'Checking organizer access…';
  else if (organizer && !signedIn) label = 'Organizer sign-in';
  else if (!snapshot) label = readError ? 'Live queue unavailable' : 'Loading Open Gym…';
  else if (s?.paused) {
    state = 'paused';
    label = s.open ? 'Queue paused' : 'Queue paused · Registration closed';
  } else if (s) {
    state = s.open ? 'open' : 'closed';
    label = s.open ? 'Registration open' : 'Registration closed';
  }
  if (snapshot && readError) label += ' · Live updates interrupted';
  if (status.textContent !== label) status.textContent = label;
  status.dataset.state = state;
}

function signupAction(name, label, person, team, unavailable = false, icon = '') {
  return action(name, icon ? label + ' ' + person.name : label,
    person.id, [team, person.membership].join('/'), unavailable, icon);
}

function fitDisplayNames() {
  for (const name of out.querySelectorAll('.pickup-player-name')) {
    const row = name.parentElement;
    name.style.removeProperty('font-size');
    let size = parseFloat(getComputedStyle(row).fontSize);
    while (name.scrollHeight > row.clientHeight && size > 7) {
      name.style.fontSize = Math.max(7, --size) + 'px';
    }
  }
}

function teamCard(team, pos) {
  const s = snapshot.session;
  const front = team.id === s.front;
  const room = 6 - team.players.length;
  const allowed = !readError && (!s.paused || organizer);
  const controls =
    (!display && room && allowed && (s.open || organizer) ? action('join', 'Add players', team.id, room) : '') +
    (!display && front && room && allowed ? action('sub', 'Add substitute', team.id, room) : '') +
    (organizer && front && room && allowed ? action('sub_override', 'Add substitute with override', team.id, room) : '');
  const label = front ? 'Up Next · ' : (display ? 'Waiting ' + pos + ' · ' : '');
  const heading = '<h3>' + label + teamLabel(team.number) + '</h3>';
  const teamHeading = organizer && allowed ? '<div class="pickup-team-heading">' + heading +
    '<details class="pickup-team-menu" name="pickup-team-actions" data-team-menu="' + esc(team.id) + '">' +
    '<summary aria-label="Actions for ' + esc(teamLabel(team.number)) + '"><span aria-hidden="true">⋯</span></summary>' +
    '<div class="pickup-team-menu-actions">' + action('reorder', 'Reorder', team.id) +
    action('remove_team', 'Remove team', team.id) + '</div></details></div>' : heading;
  const roster = team.players.map(p => '<li><span class="pickup-player-name">' + esc(p.name) +
    (p.sub ? '<span class="pickup-tag">SUB</span>' : '') + '</span>' +
    (organizer && allowed ? '<div class="pickup-player-actions">' +
      signupAction(p.sub ? 'withdraw_sub' : 'leave', 'Remove', p, team.id, false, '×') +
      (p.sub ? '' : signupAction('move', 'Transfer', p, team.id, false, '⇄')) + '</div>' : '') + '</li>').join('');
  return '<article class="pickup-team" data-front="' + front + '">' + teamHeading +
    '<p class="muted">' + (room ? room + (room === 1 ? ' spot open' : ' spots open') : 'Full · 6 players') + '</p>' +
    (roster ? '<ul class="pickup-roster">' + roster + '</ul>' : '') +
    (controls ? '<div class="pickup-actions">' + controls + '</div>' : '') + '</article>';
}

function queue() {
  const s = snapshot.session;
  const queueActions = organizer ? '' : '<div class="pickup-actions pickup-queue-actions">' +
    '<a class="button secondary" href="./display/">Kiosk</a>' +
    action('request_profile', 'Register New Player', '', '', readError) + '</div>';
  if (!s) return queueActions + '<section class="pickup-panel"><h2>The queue is closed</h2><p>An organizer will open the next session.</p></section>';
  const allowed = !readError && (organizer || !s.paused);
  const upNext = snapshot.up_next;
  let summary = '';
  if (!s.front) summary = '<p>No teams are waiting. Choose an open team to sign up.</p>';
  else if (s.front_room > 0) summary = '<p>Up Next needs ' + s.front_room + (s.front_room === 1 ? ' more player.' : ' more players.') + '</p>';
  else summary = '<p>Up Next is full and ready to be called.</p>';
  return queueActions + '<section class="pickup-panel"><h2>' + (s.front ? 'Up Next · ' + teamLabel(s.front_number) : 'Queue') + '</h2>' +
    summary + '<div class="pickup-control-groups"><div class="pickup-actions" role="group" aria-label="Queue progression">' +
    action('next', 'Next Team', s.front, '', !allowed || !s.front || s.front_room !== 0) +
    (s.can_skip && s.front_room > 0 ? action('skip', 'Skip Team', s.front, '', !allowed) : '') +
    action('previous', 'Previous Team', s.undo, '', !allowed || !s.undo) + '</div>' +
    (organizer ? action('add_team', 'Add empty team', '', '', !allowed) : '') + '</div></section>' +
    '<div class="pickup-grid">' + (upNext ? teamCard(upNext) : '') +
    snapshot.teams.filter(t => t.id !== upNext?.id).map(t => teamCard(t)).join('') + '</div>' +
    (s.total > 20 ? '<div class="pickup-pager">' + action('queue_page', 'Earlier teams', offset - 20, '', offset === 0) +
      '<span>Positions ' + (offset + 1) + '–' + Math.min(offset + 20, s.total) + ' of ' + s.total + '</span>' +
      action('queue_page', 'Later teams', offset + 20, '', offset + 20 >= s.total) + '</div>' : '');
}

function mySignups() {
  const s = snapshot.session;
  const allowed = Boolean(s && !s.paused && !readError);
  return '<section class="pickup-panel"><h2>My Signups</h2><p>These signups were made from this browser.</p>' +
    (myRows?.length ? '<ul class="pickup-list">' + myRows.slice(0,20).map(p => '<li><strong>' + esc(p.name) +
      '</strong> · ' + teamLabel(p.number) + (p.sub ? ' · Substitute' : '') + '<div class="pickup-actions">' +
      signupAction(p.sub ? 'withdraw_sub' : 'leave', p.sub ? 'Withdraw substitute' : 'Leave team', p, p.team, !allowed) +
      (p.sub ? '' : signupAction('move', 'Transfer', p, p.team, !allowed)) + '</div></li>').join('') + '</ul>' +
      pager('mine_page', mineOffset, 20, myRows.length > 20) :
      (s && !myRows ? '<p>Loading signups…</p>' : '<p>No signups on this browser.</p>')) +
    action('manage', 'Manage a signup with a personal PIN', '', '', !allowed) + '</section>';
}

function sessionControls() {
  const s = snapshot.session;
  return '<section id="session-controls" class="pickup-panel"><div class="pickup-heading"><h2>Session Management</h2>' +
    action('logout', 'Sign out') + '</div><div class="pickup-control-groups">' +
    '<div class="pickup-actions" role="group" aria-label="Session and queue availability">' +
    (s ? action(s.open ? 'close' : 'reopen', s.open ? 'Close registrations' : 'Reopen registrations', '', '', readError) +
      action(s.paused ? 'resume' : 'pause', s.paused ? 'Resume queue' : 'Pause queue', '', '', readError) :
      action('start', 'Start session', '', '', readError)) +
    '</div><div class="pickup-actions" role="group" aria-label="Session administration">' +
    action('shared_pin', 'Set shared PIN', '', '', readError) +
    (s ? action('end', 'End session', '', '', s.open || readError) : '') + '</div></div></section>';
}

function organizerHeader() {
  lastSessionControls = sessionControls();
  return lastSessionControls + '<nav class="pickup-tabs" aria-label="Organizer sections">' +
    [['queue', 'Queue Management'], ['requests', 'Player Requests (' + snapshot.pending + ')'], ['players', 'Player Directory']]
      .map(([key, label]) => '<button type="button" data-view="' + key + '"' +
        (key === view ? ' aria-current="page"' : '') + '>' + label + '</button>').join('') + '</nav>';
}

function directoryPanel() {
  const title = view === 'requests' ? 'Player Requests' : 'Player Directory';
  return '<section class="pickup-panel"><div class="pickup-heading"><h2>' + title + '</h2>' +
    (view === 'players' ? action('create_profile', 'Create player', '', '', readError) : '') + '</div>' +
    searchBox('directory-search') + '<div id="directory-results"></div></section>';
}

function render(force = false) {
  status();
  if (!client) {
    out.textContent = 'Open Gym needs an isolated Supabase configuration on this preview.';
    return;
  }
  if (organizer && initialized && !signedIn) {
    if ($('organizer-login') && !force) return;
    out.innerHTML = '<section class="pickup-panel"><h2>Organizer sign-in</h2>' +
      '<form class="pickup-form" id="organizer-login"><label>Email<input name="email" type="email" autocomplete="username" required></label>' +
      '<label>Password<input name="password" type="password" autocomplete="current-password" required></label>' +
      '<button type="submit" class="button">Sign in</button></form></section>';
    return;
  }
  if (!snapshot) {
    out.textContent = readError ? 'Could not load Open Gym. Reconnecting automatically…' : '';
    return;
  }
  if (organizer && !snapshot.organizer) {
    out.innerHTML = '<section class="pickup-panel"><h2>Organizer access required</h2>' +
      '<p>This COS Volleyball account is not an organizer.</p>' + action('logout', 'Sign out') + '</section>';
    return;
  }
  if (display) {
    out.innerHTML = snapshot.teams.length ?
      teamCard(snapshot.teams[0], 0) + '<div class="pickup-grid">' +
      snapshot.teams.slice(1).map((team, index) => teamCard(team, index + 1)).join('') + '</div>' :
      '<article class="pickup-team"><h2>No teams waiting</h2></article>';
    fitDisplayNames();
    return;
  }
  for (const tab of document.querySelectorAll('.pickup-tabs [data-view]')) {
    if (tab.dataset.view === view) tab.setAttribute('aria-current', 'page');
    else tab.removeAttribute('aria-current');
  }
  const active = document.activeElement;
  const activeData = out.contains(active) ? { ...active.dataset } : {};
  const openTeam = out.querySelector('.pickup-team-menu[open]')?.dataset.teamMenu;
  const activeMenu = active?.closest('.pickup-team-menu')?.dataset.teamMenu;
  if (!force && $('directory-search') && ['players', 'requests'].includes(view)) {
    const controls = sessionControls();
    if (lastSessionControls !== controls) {
      $('session-controls').outerHTML = controls;
      lastSessionControls = controls;
    }
    const counter = out.querySelector('[data-view="requests"]');
    if (counter) counter.textContent = 'Player Requests (' + snapshot.pending + ')';
    return;
  }
  out.innerHTML = (organizer ? organizerHeader() : '') +
    (view === 'queue' ? queue() : view === 'mine' ? mySignups() : directoryPanel());
  for (const menu of out.querySelectorAll('.pickup-team-menu')) {
    if (menu.dataset.teamMenu === openTeam) menu.open = true;
    if (menu.dataset.teamMenu === activeMenu && active.matches('summary')) {
      menu.querySelector('summary').focus({ preventScroll: true });
    }
  }
  if (activeData.action || activeData.view) {
    const replacement = Array.from(out.querySelectorAll('[data-action], [data-view]')).find(b =>
      b.dataset.action === activeData.action && b.dataset.id === activeData.id && b.dataset.view === activeData.view);
    replacement?.focus({ preventScroll: true });
  }
  if ($('directory-search')) $('directory-search').value = pageSearch;
}

async function refreshDirectory() {
  if (!$('directory-results')) return;
  const type = view === 'requests' ? 'requests' : 'admin';
  const stamp = JSON.stringify([type, pageSearch, pageOffset, snapshot?.directory_revision]);
  if (directoryInFlight === stamp || (directoryRead === stamp && $('directory-results').firstElementChild)) return;
  const generation = ++pageVersion;
  directoryInFlight = stamp;
  try {
    const rows = await rpc('directory', params(type, pageSearch, pageOffset));
    if (generation !== pageVersion || !$('directory-results')) return;
    if (!rows.length && pageOffset) {
      pageOffset = Math.max(0, pageOffset - 40);
      void refreshDirectory();
      return;
    }
    directoryRead = stamp;
    const key = JSON.stringify([type, pageOffset, rows]);
    if (key === lastDirectory && $('directory-results').firstElementChild) return;
    lastDirectory = key;
    directory = new Map(rows.slice(0,40).map(p => [p.id,p]));
    $('directory-results').innerHTML = rows.length ? '<ul class="pickup-list">' +
      Array.from(directory.values()).map(p => '<li><strong>' + esc(p.name) + '</strong>' +
        (p.active === false ? '<span class="pickup-tag">INACTIVE</span>' : '') +
        (p.similar?.length ? '<p class="muted">Similar names: ' + esc(p.similar.join(', ')) + '</p>' : '') +
        (p.same_pending_name ? '<p class="muted">Another pending request has the same name.</p>' : '') +
        '<div class="pickup-actions">' + (type === 'requests'
          ? action('approve_direct', 'Approve', p.id) + action('approve_profile', 'Edit and approve', p.id) +
            action('reject_profile', 'Reject', p.id)
          : action('edit_profile', 'Edit', p.id) + action('reset_pin', 'Reset PIN', p.id) +
            action('active_profile', p.active ? 'Deactivate' : 'Reactivate', p.id, !p.active)) + '</div></li>').join('') +
      '</ul>' + pager('directory_page', pageOffset, 40, rows.length > 40) : '<p>No matching players.</p>';
  } catch {
    if (generation === pageVersion && $('directory-results')) $('directory-results').textContent = 'Could not load players. Try searching again.';
  } finally {
    if (directoryInFlight === stamp) directoryInFlight = '';
  }
}

function pager(name, position, size, more) {
  return position || more ? '<div class="pickup-pager">' +
    action(name, 'Previous page', position - size, '', !position) +
    action(name, 'Next page', position + size, '', !more) + '</div>' : '';
}

const titles = {
  join: 'Add players', sub: 'Add a substitute', sub_override: 'Add a substitute with override',
  request_profile: 'Register New Player', approve_profile: 'Edit and approve player', reject_profile: 'Reject request',
  create_profile: 'Create player', edit_profile: 'Edit player', reset_pin: 'Reset personal PIN',
  active_profile: 'Change player availability', shared_pin: 'Set shared PIN', leave: 'Leave team',
  withdraw_sub: 'Withdraw substitute', move: 'Transfer player', manage: 'Manage my signup',
  next: 'Next Team', previous: 'Previous Team', skip: 'Skip Team', reorder: 'Reorder team',
  remove_team: 'Remove team', start: 'Start session', end: 'End session', close: 'Close registrations',
  reopen: 'Reopen registrations', pause: 'Pause queue', resume: 'Resume queue', add_team: 'Add empty team'
};
const prompts = {
  start: 'Open a new queue with four empty teams.',
  end: 'This permanently clears the queue, signups, cooldowns and Previous Team for this session. The player directory and pending requests will remain.',
  close: 'New regular signups and transfers into empty teams will stop. The queue and eligible substitutes can still proceed.',
  reopen: 'Allow new regular signups and transfers into empty teams.',
  pause: 'Freeze public queue changes. Players can still request directory profiles.',
  resume: 'Allow public queue changes under the current registration status.',
  add_team: 'Add a new empty team at the end of the queue.',
  remove_team: 'Remove this team and all its signups from the queue.',
  skip: 'Move Up Next behind the next occupied team and release its substitutes.',
  next: 'Call all six players on Up Next to play. This advances the queue.',
  previous: 'Restore the last called team when it still fits the queue and current signups.',
  leave: 'Confirm that this player should leave their team.',
  withdraw_sub: 'Confirm that this player should release their substitute spot.',
  reject_profile: 'Delete this pending player request.'
};

function openDialog(name, id, extra) {
  const s = snapshot.session;
  const person = directory.get(id);
  const queuePicker = ['join', 'sub', 'sub_override', 'manage'].includes(name);
  const targetPicker = ['move', 'reorder'].includes(name);
  const revisionBound = revisionActions.includes(name);
  const payload = revisionBound ? { revision: s.revision } : {};
  if (['next','previous','skip'].includes(name)) payload.target = id;
  if (['join','sub','sub_override','remove_team','reorder'].includes(name)) payload.team = id;
  if (['leave','move','withdraw_sub','reset_pin','active_profile','edit_profile'].includes(name)) payload.player = id;
  if (['leave','move','withdraw_sub'].includes(name)) [payload.from_team, payload.membership] = extra.split('/');
  if (['edit_profile','reset_pin','active_profile'].includes(name)) payload.version = person.version;
  if (['approve_profile','reject_profile'].includes(name)) payload.request = id;
  if (name === 'active_profile') {
    payload.active = extra === 'true';
    if (!payload.active) payload.revision = s?.revision ?? null;
  }
  if (name === 'end') payload.confirm = true;
  if (name === 'sub_override') payload.override = true;
  form = {
    name, payload, session: s?.id ?? null, mode: queuePicker ? name : null,
    max: name === 'join' ? Number(extra) : 1, selections: new Map(), team: null,
    query: '', offset: 0, targetOffset: 0, targetPicker, attempt: null,
    choiceRevision: s?.revision, targetRevision: s?.revision
  };
  const current = form;
  current.checkingQueueOrganizer = Boolean(queueAuth && sharedPinActions.includes(name));
  renderDialog(person);
  if (current.checkingQueueOrganizer) {
    void verifiedQueueOrganizer().then(userId => {
      if (form !== current || !dialog.open || current.blocked) return;
      current.checkingQueueOrganizer = false;
      current.queueOrganizer = userId;
      renderDialog(person);
      reviewDialog();
    });
  }
}

function renderDialog(person, restoringSignup = false) {
  const s = snapshot.session;
  const { name, payload, mode: queuePicker, targetPicker } = form;
  const profile = ['request_profile','create_profile','edit_profile','approve_profile'].includes(name);
  const pinChange = ['reset_pin', 'shared_pin'].includes(name);
  const needsSharedPin = sharedPinActions.includes(name) && !form.checkingQueueOrganizer &&
    !form.queueOrganizer && !(organizer && snapshot.organizer === true);
  const text = prompts[name] ?? (name === 'active_profile' ? (payload.active
    ? 'Allow this profile to sign up again.' : 'Deactivate this profile and remove its queue and substitute spots.') : '');
  $('dialog-title').textContent = titles[name];
  const teamNumber = name === 'previous' ? s.undo_number : ['next','skip'].includes(name) ? s.front_number : null;
  $('fields').inert = false;
  $('fields').innerHTML = (text ? '<p class="pickup-help">' + esc(text) + '</p>' : '') +
    (teamNumber ? '<p><strong>' + teamLabel(teamNumber) + '</strong></p>' : '') +
    (name === 'request_profile' ? '<p>Use your own name and choose a PIN. If you enter a nickname, it will appear as your public name. An organizer must approve your profile before you can sign up.</p>' : '') +
    (profile ? profileFields(person, ['request_profile','create_profile'].includes(name)) : '') +
    (name === 'sub_override' ? '<p>Override the occupied-team distance rule for this substitute.</p>' : '') +
    (queuePicker ? searchBox('selection-search') + '<div id="chosen" class="pickup-choice-count"></div>' : '') +
    (!organizer && signupModes.includes(name) ? action('request_profile', 'Register New Player') : '') +
    (queuePicker ? '<div id="choices"></div>' : '') +
    (name === 'manage' ? '<div id="self-controls"></div>' : '') +
    (targetPicker ? '<div id="teams-choice"></div>' : '') +
    (pinChange ? pin('pin', name === 'shared_pin' ? 'New shared PIN' : 'New personal PIN') + pin('confirm_pin', 'Confirm new PIN') : '') +
    (needsSharedPin ? pin('pin','Shared Open Gym PIN') : '');
  $('submit-action').textContent = name === 'request_profile' ? 'Send request' :
    name === 'join' ? 'Confirm signup' : name === 'end' ? 'Confirm end session' : 'Confirm';
  dialog.querySelector('[data-close]').setAttribute('aria-label', signupDraft ? 'Back to signup' : 'Close dialog');
  notice('form-message', form.checkingQueueOrganizer ? 'Checking organizer access…' : '');
  $('submit-action').disabled = queuePicker || targetPicker || form.checkingQueueOrganizer || form.blocked;
  const search = $('selection-search');
  if (search) search.value = form.query;
  if (!dialog.open) dialog.showModal();
  else (search ?? $('fields').querySelector('[name="first"]'))?.focus();
  if (restoringSignup) reviewDialog();
  else if (queuePicker) void refreshChoices();
  if (targetPicker) void refreshTargets();
}

function dismissDialog() {
  if (!signupDraft) {
    dialog.close();
    return;
  }
  form = signupDraft;
  signupDraft = null;
  form.choiceDirectoryRevision = null;
  form.choicesUnverified = true;
  form.loadingChoices = false;
  form.blocked = false;
  renderDialog(undefined, true);
}

function updateSelection() {
  if (!form || !$('chosen')) return;
  const signup = signupModes.includes(form.mode);
  const availability = signup && form.choicesUnverified;
  const count = availability ? form.selections.size + ' selected · ' +
    (form.loadingChoices ? 'Checking availability…' : 'Availability unverified') :
    form.selections.size + ' of ' + form.max + ' selected';
  const showNames = !signup || form.choiceDirectoryRevision === snapshot.directory_revision;
  $('chosen').innerHTML = '<p>' + count + '</p>' +
    (showNames && form.selections.size ? '<div class="pickup-actions">' + Array.from(form.selections.values(), p =>
      action('deselect', 'Remove ' + p.name, p.id)).join('') + '</div>' : '');
  $('submit-action').disabled = pending || form.choicesUnverified || form.blocked ||
    !form.selections.size || form.selections.size > form.max ||
    (form.mode === 'manage' && (!form.operation || (form.operation === 'move' && !form.team)));
}

async function refreshChoices(reconcile = false) {
  if (!form?.mode || !$('choices') || form.attempt || form.blocked) return;
  const current = form;
  const generation = ++dialogVersion;
  const results = $('choices');
  const selected = Array.from(current.selections.keys());
  const signup = signupModes.includes(current.mode);
  const directoryRevision = snapshot.directory_revision;
  const message = signup ? 'No eligible players match. Already registered, cooling down or otherwise ineligible players are hidden.' :
    'No current signups match this search.';
  current.loadingChoices = true;
  current.choicesUnverified = true;
  results.inert = true;
  updateSelection();
  try {
    const [rows, eligibility] = await Promise.all([
      rpc('directory', params(current.mode, current.query, current.offset, current.payload.team)),
      signup ? rpc('signup_status', {
        p_team: current.payload.team, p_mode: current.mode, p_players: selected
      }) : null
    ]);
    if (generation !== dialogVersion || form !== current || !dialog.open) return;
    if (eligibility) {
      if (directoryRevision !== snapshot.directory_revision) {
        void refreshChoices(true);
        return;
      }
      current.choiceRevision = eligibility.revision;
      if (snapshot.session?.id === eligibility.session && snapshot.session.revision > eligibility.revision) return;
      current.max = eligibility.session === current.session ?
        Math.min(current.mode === 'join' ? 6 : 1, eligibility.room) : 0;
      let removed = 0;
      for (const id of selected) {
        if (!current.selections.has(id)) continue;
        if (Object.hasOwn(eligibility.labels, id)) {
          current.selections.set(id, { id, name: eligibility.labels[id] });
        } else {
          current.selections.delete(id);
          removed++;
        }
      }
      if (reconcile) {
        const conflict = !current.max ? 'This team no longer has an eligible spot.' :
          removed ? 'Unavailable players were removed. Review your selection and current spots.' :
            current.selections.size > current.max ? 'There are fewer spots now. Remove players until your selection fits.' : '';
        notice('form-message', conflict, Boolean(conflict));
      }
    }
    results.innerHTML = !current.max ? '<p>No available spots.</p>' : rows.length ?
      '<fieldset class="pickup-choices"><legend>Eligible players</legend>' +
      rows.slice(0,40).map((person, i) => '<label><input type="' + (current.mode === 'join' ? 'checkbox' : 'radio') +
        '" data-choice="' + i + '" name="choice" value="' + esc(person.id) + '"' +
        (current.selections.has(person.id) ? ' checked' : '') + '>' + esc(person.name) + '</label>').join('') +
      '</fieldset>' + pager('choice_page', current.offset, 40, rows.length > 40) : '<p>' + message + '</p>';
    current.options = rows;
    current.choiceDirectoryRevision = directoryRevision;
    current.choicesUnverified = false;
  } catch {
    if (generation !== dialogVersion || form !== current) return;
    current.options = [];
    results.textContent = signup ? 'Could not load eligible players. Retrying when Open Gym reconnects.' :
      'Could not load eligible players. Search again to retry.';
  } finally {
    if (generation === dialogVersion && form === current) {
      current.loadingChoices = false;
      results.inert = current.choicesUnverified;
      updateSelection();
    }
  }
}

function reviewDialog() {
  if (!form || !dialog.open) return;
  const signup = signupModes.includes(form.mode);
  const directoryChanged = signup && form.choiceDirectoryRevision !== snapshot.directory_revision;
  if (directoryChanged) {
    $('choices').replaceChildren();
    $('chosen').replaceChildren();
    form.options = [];
  }
  if (form.attempt || form.blocked || pending) return;
  const s = snapshot.session;
  const { name, payload, session } = form;
  if (signup && s?.id !== session) {
    form.blocked = true;
    $('submit-action').disabled = true;
    notice('form-message', 'This Open Gym session changed. Close this dialog and check the current queue.', true);
  } else if (signup && !form.loadingChoices &&
    (directoryChanged || form.choicesUnverified || s.revision !== form.choiceRevision)) {
    void refreshChoices(true);
  } else if ((revisionActions.includes(name) || (name === 'active_profile' && !payload.active)) &&
    ((s?.revision ?? null) !== payload.revision || (s?.id ?? null) !== session)) {
    form.blocked = true;
    $('submit-action').disabled = true;
    const number = name === 'previous' ? s?.undo_number : ['next','skip'].includes(name) ? s?.front_number : null;
    const target = number ? ' The current target is ' + teamLabel(number) + '.' : '';
    notice('form-message', 'The queue changed.' + target + ' Close this dialog and review the latest queue before confirming.', true);
  } else if ((form.targetPicker || form.operation === 'move') && s?.revision !== form.targetRevision) {
    void refreshTargets();
  }
}

async function refreshTargets() {
  const current = form;
  const element = $('teams-choice');
  if (!current || !element || current.attempt || current.blocked) return;
  const serial = ++dialogVersion;
  element.textContent = 'Loading teams…';
  $('submit-action').disabled = true;
  try {
    const next = await rpc('read', readArgs(current.targetOffset));
    if (form !== current || serial !== dialogVersion || !dialog.open) return;
    if (next.session?.id !== current.session) throw new Error('Session changed');
    current.targetRevision = next.session.revision;
    const reorder = current.name === 'reorder';
    const source = current.mode === 'manage' ? current.selections.values().next().value?.team : current.payload.from_team;
    const targets = next.teams.filter(team => reorder ? team.id !== current.payload.team :
      team.id !== source && team.players.length < 6 &&
        (next.session.open || organizer || team.players.some(p => !p.sub)));
    if (!targets.some(t => t.id === current.team)) current.team = null;
    element.innerHTML = '<label>' + (reorder ? 'Move to this team’s position' : 'Transfer to') +
      '<select id="target-team" required><option value="">Choose a team</option>' +
      targets.map(t => '<option value="' + esc(t.id) + '"' + (t.id === current.team ? ' selected' : '') +
        '>' + teamLabel(t.number) + (reorder ? '' : ' · ' + (6 - t.players.length) + ' open') + '</option>').join('') +
      '</select></label>' + (!targets.length ? '<p>No eligible teams on this page.</p>' : '') +
      pager('target_page',current.targetOffset,20,current.targetOffset + 20 < next.session.total);
    $('submit-action').disabled = current.blocked || !current.team;
  } catch {
    if (serial === dialogVersion && form === current) element.textContent = 'Could not load teams. Close and reopen this dialog.';
  }
}

function loadSelfControls(person) {
  form.operation = null;
  form.team = null;
  $('self-controls').innerHTML = '<label>Action<select id="self-action" required><option value="">Choose an action</option>' +
    (person.team ? '<option value="leave">Leave team</option><option value="move">Transfer to another team</option>' : '') +
    (person.sub_team ? '<option value="withdraw_sub">Withdraw substitute</option>' : '') +
    '</select></label><div id="teams-choice"></div>' + pin('pin','Your personal PIN');
}

function clearStatus() {
  notice('pickup-message', '');
}

function changeView(next) {
  if (view === next) return;
  view = next;
  pageOffset = 0;
  mineOffset = 0;
  myRows = null;
  pageSearch = '';
  pageVersion++;
  directoryInFlight = '';
  clearStatus();
  if (!organizer) history.replaceState(null, '', '#' + next);
  render(true);
  void refresh();
}

function onClick(event) {
  const teamMenu = organizer ? out.querySelector('.pickup-team-menu[open]') : null;
  if (teamMenu && !teamMenu.contains(event.target)) teamMenu.open = false;
  const button = event.target.closest('button');
  if (!button || button.disabled || pending) return;
  if (button.hasAttribute('data-close')) {
    dismissDialog();
    return;
  }
  if (button.dataset.view) {
    changeView(button.dataset.view);
    return;
  }
  const { action: name, id, extra } = button.dataset;
  if (!name) return;
  if (name === 'logout') {
    button.disabled = true;
    clearStatus();
    void client.auth.signOut({ scope: 'local' }).then(({ error }) => {
      if (error) {
        button.disabled = false;
        notice('pickup-message','Could not sign out. Try again.',true);
      }
    });
    return;
  }
  if (name === 'queue_page') {
    offset = Number(id);
    void refresh();
  } else if (name === 'mine_page') {
    mineOffset = Number(id);
    void refresh();
  } else if (name === 'directory_page') {
    pageOffset = Number(id);
    void refreshDirectory();
  } else if (name === 'choice_page') {
    form.offset = Number(id);
    void refreshChoices();
  } else if (name === 'deselect') {
    form.selections.delete(id);
    const checkbox = Array.from(dialog.querySelectorAll('[data-choice]')).find(input => input.value === id);
    if (checkbox) checkbox.checked = false;
    if (form.mode === 'manage') {
      form.operation = null;
      $('self-controls').replaceChildren();
    }
    updateSelection();
  } else if (name === 'target_page') {
    form.targetOffset = Number(id);
    void refreshTargets();
  } else if (snapshot && !readError && (organizer ? snapshot.organizer : true)) {
    if (name === 'approve_direct') void approveDirect(id, button);
    else {
      if (teamMenu?.contains(button)) {
        teamMenu.open = false;
        teamMenu.querySelector('summary').focus({ preventScroll: true });
      }
      if (name === 'request_profile' && dialog.contains(button) && signupModes.includes(form?.mode)) {
        clearTimeout(timer);
        dialogVersion++;
        signupDraft = form;
      }
      openDialog(name, id, extra);
    }
  }
}

function onTeamMenuKey(event) {
  if (event.key !== 'Escape' || dialog.open) return;
  const teamMenu = out.querySelector('.pickup-team-menu[open]');
  if (!teamMenu) return;
  teamMenu.open = false;
  if (teamMenu.contains(event.target)) teamMenu.querySelector('summary').focus({ preventScroll: true });
}

function onInput(event) {
  const { target } = event;
  if (target.id === 'directory-search') {
    pageSearch = target.value;
    pageOffset = 0;
    pageVersion++;
    directoryInFlight = '';
    clearTimeout(timer);
    timer = setTimeout(refreshDirectory, 180);
  } else if (target.id === 'selection-search') {
    form.query = target.value;
    form.offset = 0;
    dialogVersion++;
    clearTimeout(timer);
    timer = setTimeout(refreshChoices, 180);
  }
}

function onChange(event) {
  const input = event.target;
  if (!form) return;
  if ('choice' in input.dataset && form.options) {
    const person = form.options[Number(input.dataset.choice)];
    if (form.mode !== 'join') form.selections.clear();
    if (input.checked && form.selections.size >= form.max) {
      input.checked = false;
      notice('form-message', 'This team has only ' + form.max + ' open spots.', true);
    } else if (input.checked) {
      form.selections.set(person.id, person);
      if (form.mode === 'manage') loadSelfControls(person);
      notice('form-message', '');
    } else {
      form.selections.delete(person.id);
    }
    updateSelection();
  } else if (input.id === 'self-action') {
    dialogVersion++;
    form.operation = input.value;
    form.targetOffset = 0;
    form.team = null;
    $('teams-choice').replaceChildren();
    if (form.operation === 'move') void refreshTargets();
    else updateSelection();
  } else if (input.id === 'target-team') {
    form.team = input.value || null;
    $('submit-action').disabled = !form.team || pending || form.blocked;
  }
}

async function login(event) {
  const loginForm = event.target;
  const button = loginForm.querySelector('button');
  if (button.disabled) return;
  const fields = new FormData(loginForm);
  button.disabled = true;
  try {
    const { error } = await client.auth.signInWithPassword({ email: fields.get('email'), password: fields.get('password') });
    if (error) throw error;
    clearStatus();
  } catch {
    notice('pickup-message','Sign-in failed. Check your credentials and connection.',true);
  } finally {
    button.disabled = false;
  }
}

async function actionArgs(name, session, payload) {
  let requestId = crypto.randomUUID();
  if (name === 'start' || name.endsWith('_profile') || name === 'reset_pin') {
    const milliseconds = await rpc('server_time', {});
    if (!Number.isSafeInteger(milliseconds) || milliseconds <= 0 || milliseconds >= 2 ** 48) {
      throw new Error('Invalid Open Gym server time.');
    }
    const time = milliseconds.toString(16).padStart(12, '0');
    requestId = time.slice(0,8) + '-' + time.slice(8) + '-7' + requestId.slice(15);
  }
  return { p_action: name, p_session_id: session, p_request_id: requestId, p_browser: token, p_payload: payload };
}

async function approveDirect(id, button) {
  const auth = authVersion;
  if (directApproval?.p_payload.request !== id) directApproval = null;
  const retrying = Boolean(directApproval);
  pending = button.disabled = true;
  notice('pickup-message', 'Approving…');
  try {
    if (!directApproval) {
      const attempt = await actionArgs('approve_profile', null, { request: id });
      if (auth !== authVersion) return;
      directApproval = attempt;
    }
    const result = await rpc('action', directApproval);
    if (auth !== authVersion) return;
    directApproval = null;
    notice('pickup-message', result.ok ? 'Player approved.' : result.error, !result.ok);
    void refresh();
  } catch (error) {
    if (auth !== authVersion) return;
    const failure = actionFailure(error, retrying);
    if (failure?.rejected) {
      directApproval = null;
      void refresh();
    }
    if (failure) {
      notice('pickup-message', failure.message, true);
    } else if (!directApproval) {
      notice('pickup-message', 'Could not reach Open Gym to start approval. Reconnect and try again.', true);
    } else {
      notice('pickup-message', 'Could not confirm approval. Click Approve again to safely retry.', true);
    }
  } finally {
    pending = button.disabled = false;
  }
}

async function submit(event) {
  event.preventDefault();
  if (event.target.id === 'organizer-login') {
    void login(event);
    return;
  }
  if (pending || !form || form.blocked || $('submit-action').disabled || event.target.id !== 'pickup-form') return;
  const current = form;
  const auth = authVersion;
  const queueAuthAtSubmit = queueAuthVersion;
  if (current.queueOrganizer) {
    pending = $('submit-action').disabled = true;
    const userId = await verifiedQueueOrganizer();
    pending = false;
    if (form !== current || !dialog.open) return;
    if (userId !== current.queueOrganizer) {
      requireSharedPin(current);
      return;
    }
    reviewDialog();
    if (current.blocked) return;
    $('submit-action').disabled = false;
  }
  const retrying = Boolean(current.attempt);
  let name = current.attempt?.p_action ?? current.name;
  let payload;
  if (!current.attempt) {
    const fields = Object.fromEntries(new FormData(event.target));
    if ('confirm_pin' in fields && fields.confirm_pin !== fields.pin) {
      notice('form-message','The two PINs must match.',true);
      return;
    }
    payload = { ...current.payload };
    for (const field of ['pin','first','last','nickname']) if (field in fields) payload[field] = fields[field];
    if (name === 'join') payload.players = Array.from(current.selections.keys());
    if (name === 'sub' || name === 'sub_override') payload.player = current.selections.keys().next().value;
    if (name === 'manage') {
      const person = current.selections.values().next().value;
      if (!person || !current.operation) return;
      name = current.operation;
      payload.player = person.id;
      payload.from_team = name === 'withdraw_sub' ? person.sub_team : person.team;
      payload.membership = name === 'withdraw_sub' ? person.sub_membership : person.membership;
    }
    if (name === 'move') payload.team = current.team;
    if (name === 'reorder') payload.relative = current.team;
    if (name === 'sub_override') name = 'sub';
  }
  pending = true;
  $('fields').inert = true;
  $('submit-action').disabled = true;
  notice('form-message','Saving…');
  let refreshAfter = false;
  let rejection = '';
  try {
    if (!current.attempt) {
      const attempt = await actionArgs(name, current.session, payload);
      if (form !== current || auth !== authVersion) return;
      current.attempt = attempt;
    }
    const data = await rpc('action', current.attempt, current.queueOrganizer ? queueAuth : client);
    if (form !== current || auth !== authVersion) return;
    if (!data.ok) {
      if (current.queueOrganizer && (data.error === 'The PIN is incorrect.' || data.error?.startsWith('Too many PIN attempts.'))) {
        current.attempt = null;
        requireSharedPin(current, data.error === 'The PIN is incorrect.' ? undefined : data.error);
        return;
      }
      rejection = data.error;
      notice('form-message', rejection, true);
      return;
    }
    dialog.close();
    const removed = data.removed_subs ? ' ' + data.removed_subs + ' substitute signup' +
      (data.removed_subs === 1 ? ' was' : 's were') + ' removed because eligibility changed.' : '';
    notice('pickup-message',name === 'request_profile' ? 'Request sent for organizer review.' :
      name === 'join' && !organizer ? 'Signup saved. Manage these players in My Signups.' + removed : 'Saved.' + removed);
    refreshAfter = true;
  } catch (error) {
    if (form !== current || auth !== authVersion) return;
    if (current.queueOrganizer && (error.status === 401 || error.status === 403)) {
      if (!retrying) current.attempt = null;
      requireSharedPin(current);
      return;
    }
    const failure = actionFailure(error, retrying);
    if (failure?.rejected) rejection = failure.message;
    notice('form-message', failure?.message ?? (current.attempt ?
      'Could not confirm the request. Reconnect and try again in this dialog to safely retry.' :
      'Could not reach Open Gym to start this request. Reconnect and try again.'), true);
  } finally {
    pending = false;
    if (form === current && dialog.open && auth === authVersion) {
      if (current.queueOrganizer && queueAuthAtSubmit !== queueAuthVersion) requireSharedPin(current);
      $('submit-action').disabled = Boolean(current.blocked);
      if (!current.attempt || rejection) $('fields').inert = false;
      if (rejection) {
        current.attempt = null;
        if (signupModes.includes(current.mode)) void refreshChoices(true);
        else if (current.targetPicker || current.operation === 'move') void refreshTargets();
        reviewDialog();
        if (/^(The queue changed|Up Next changed|There is no longer a matching call|This Open Gym session|That signup changed|That signup no longer exists|This player profile changed)/.test(rejection)) {
          $('submit-action').disabled = true;
          if (!current.blocked) notice('form-message', rejection + ' Close this dialog and review the current state.', true);
          // Keep the dialog available to show the fresh queue target after refresh.
          if (!revisionActions.includes(name)) current.blocked = true;
        }
      }
      if (sharedPinActions.includes(name)) reviewDialog();
    }
    if (refreshAfter || rejection) void refresh();
  }
}

if (dialog) {
  dialog.addEventListener('close', () => {
    form = null;
    signupDraft = null;
    dialogVersion++;
    $('fields').inert = false;
    $('fields').replaceChildren();
  });
  dialog.addEventListener('cancel', event => {
    if (pending || signupDraft) event.preventDefault();
    if (!pending && signupDraft) dismissDialog();
  });
  document.addEventListener('click', onClick);
  if (organizer) document.addEventListener('keydown', onTeamMenuKey);
  document.addEventListener('submit', submit);
  document.addEventListener('input', onInput);
  document.addEventListener('change', onChange);
}
if (display) {
  new ResizeObserver(fitDisplayNames).observe(out);
  void document.fonts.ready.then(fitDisplayNames);
}
render();
if (client) {
  bindAuth();
  bindQueueAuth();
  watch(client, refresh);
  void refresh();
}
