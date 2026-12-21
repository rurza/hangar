// Settings › Signing: a card for each certificate Hangar keeps (signing-model.js). A card shows what its certificate
// says about itself, never the identity: the .p12 and its password stay on the server. Hangar creates only the one for
// VM builds, and only when its card's Create (or Renew) is confirmed, or `hangar signing create` is run.

import { api } from '../api.js';
import { button, card, confirm, field, h, replaceChildren, toast } from '../ui.js';
import { certificateDay as day, foundCertificates } from '../signing-model.js';
import { problem, withBusy } from './setup.js';

const DAY = 86_400_000;
// The server may look up online what issued an imported certificate.
const IMPORT_TIMEOUT_MS = 90_000;

function fact(label, value) {
  return h('div', { class: 'fact' },
    h('dt', { class: 'fact-label' }, label),
    h('dd', { class: 'fact-value settings-value' }, value));
}

function headline(dot, text) {
  return h('p', { class: 'card-headline settings-state' },
    h('span', { class: ['online-dot', dot], 'aria-hidden': 'true' }), text);
}

/** The headline for a stored certificate: its state and date. */
function stateLine(status) {
  const expires = status.identity.expiresAt;
  if (status.state === 'expired') return headline('failure', `Expired on ${day(expires)}`);
  if (status.state === 'expiring') {
    const days = Math.max(0, Math.ceil((new Date(expires) - Date.now()) / DAY));
    return headline('warning', `Expires ${days === 0 ? 'today' : `in ${days} ${days === 1 ? 'day' : 'days'}`}, on ${day(expires)}`);
  }
  return headline('online', `Active until ${day(expires)}`);
}

/**
 * The card of one of the `signingKinds`. `getSettings` gives the `/settings` status, for whether a team key is set:
 * creating a certificate needs one.
 */
export function signingCard(kind, getSettings, { signal }) {
  const element = card({ class: 'settings-card', role: 'group', 'aria-label': kind.title });
  let status = null;
  let importing = false;
  // The `foundCertificates`, the server Mac's own only when this page is open on that Mac. Null until loaded.
  let keychain = null;

  function show(...content) {
    replaceChildren(element, h('h3', { class: 'signing-card-title' }, kind.title), ...content);
  }

  async function load() {
    try {
      status = await api.get(kind.path, { signal });
    } catch (error) {
      if (error.code === 'aborted') return;
      show(problem(error.message));
      return;
    }
    render();
  }

  function render() {
    if (!status) return;
    if (importing) {
      show(importForm());
      return;
    }
    const teamKey = getSettings()?.appStoreConnect?.kind === 'team';
    const identity = status.identity;
    const actions = [];

    if (!identity) {
      let note = null;
      if (kind.creates && teamKey) actions.push(createButton('Create Hangar’s Signing Certificate', 'primary'));
      actions.push(button('Import .p12', { onClick: () => { importing = true; render(); focusFirst(); } }));
      if (kind.creates && !teamKey) note = 'Creating a certificate needs a team App Store Connect key (with an Issuer ID). You can still import a .p12 you have.';
      else if (kind.creates && !status.canCreate) note = status.createBlockedReason;
      show(
        headline('', 'No certificate'),
        h('p', { class: 'card-detail' }, kind.empty),
        note ? h('p', { class: 'card-note' }, note) : null,
        keychainSection(),
        h('div', { class: 'card-actions' }, actions));
      if (keychain === null) loadKeychain();
      return;
    }

    if (kind.creates && teamKey && status.state !== 'active') actions.push(createButton('Renew', 'primary'));
    actions.push(removeButton());
    const note = kind.note(status, teamKey);
    const origin = identity.origin === 'created'
      ? `Created by Hangar on ${day(identity.createdAt)}`
      : `Imported on ${day(identity.createdAt)}`;
    show(
      stateLine(status),
      h('dl', { class: 'facts' },
        fact('Certificate', identity.name),
        identity.teamID ? fact('Team ID', identity.teamID) : null,
        fact('Origin', origin)),
      note ? h('p', { class: 'card-note' }, note) : null,
      h('div', { class: 'card-actions' }, actions));
  }

  async function loadKeychain() {
    keychain = [];
    const [local, machines] = await Promise.all([
      api.get(kind.keychainPath, { signal }).catch((error) => (error.code === 'aborted' ? null : [])),
      api.get('/machines', { signal }).catch(() => []),
    ]);
    if (local === null) return;
    keychain = foundCertificates(kind, local, machines);
    if (status && !status.identity && !importing) render();
  }

  /** Waits for a machine's worker to export the certificate; resolves to the server's signing status. */
  async function followImport(started, control) {
    let current = started;
    const deadline = Date.now() + 6 * 60_000;
    while (current.state === 'waiting' || current.state === 'exporting') {
      control.textContent = current.state === 'waiting'
        ? `Asking ${current.machineName}…`
        : `Click Allow on ${current.machineName}…`;
      if (Date.now() > deadline) throw new Error(`${current.machineName} did not answer.`);
      await new Promise((resolve) => setTimeout(resolve, 2000));
      current = await api.get(`/signing/keychain/imports/${current.id}`, { signal });
    }
    if (current.state === 'failed') throw new Error(current.message ?? 'The export failed.');
    return current.status;
  }

  /** The keychains' certificates, each one click away: Hangar exports it with its key and imports it. */
  function keychainSection() {
    if (keychain === null) return null;
    if (keychain.length === 0) {
      return h('p', { class: 'card-note' },
        'Is the certificate in a Mac’s keychain? Add that Mac to Hangar and it shows up here, or run ',
        h('code', null, kind.importCommand), ' in Terminal on it.');
    }
    const anyRemote = keychain.some((entry) => entry.source);
    return h('div', { class: 'keychain-identities' },
      h('p', { class: 'card-detail' }, 'Certificates in your Macs’ keychains:'),
      h('ul', { class: 'keychain-list' }, keychain.map(({ identity, source }) => {
        const use = button('Use This Certificate', {
          kind: keychain.length === 1 ? 'primary' : 'secondary',
          onClick: async () => {
            const label = use.textContent;
            use.disabled = true;
            try {
              if (source) {
                const started = await api.post(
                  '/signing/keychain/import',
                  { sha1: identity.sha1, machineID: source.id, kind: kind.importKind }, { signal });
                status = await followImport(started, use);
              } else {
                use.textContent = 'Click Allow on this Mac…';
                status = await api.post(
                  '/signing/keychain/import',
                  { sha1: identity.sha1, kind: kind.importKind }, { signal, timeoutMs: 180_000 });
              }
              toast(`Imported the ${kind.name}`, 'success');
              render();
            } catch (error) {
              use.disabled = false;
              use.textContent = label;
              if (error.code !== 'aborted') toast(error.message, 'error');
            }
          },
        });
        return h('li', { class: 'keychain-item' },
          h('div', null,
            h('p', { class: 'signing-title' }, identity.name),
            h('p', { class: 'card-note' },
              `${source ? `On ${source.name}` : 'On this Mac'} · team ${identity.teamID ?? 'unknown'} · until ${day(identity.expiresAt)}`)),
          use);
      })),
      h('p', { class: 'card-note' },
        anyRemote
          ? 'macOS asks on the Mac that has the certificate to allow exporting its private key: click Allow there. '
            + 'A Mac’s worker picks the request up within 30 seconds. Nothing is written to disk.'
          : 'macOS asks once to allow exporting the private key; click Allow. Nothing is written to disk.'));
  }

  function focusFirst() {
    element.querySelector('input, button')?.focus();
  }

  function createButton(label, kind) {
    const control = button(label, {
      kind,
      disabled: !status.canCreate,
      onClick: async () => {
        const renewing = Boolean(status.identity);
        const revokes = renewing && status.identity.origin === 'created';
        const confirmed = await confirm({
          title: renewing ? 'Renew the signing certificate?' : 'Create Hangar’s signing certificate?',
          message: (renewing
            ? 'Hangar creates a new Apple Development certificate through your App Store Connect key and switches to it. '
              + (revokes ? 'Then it revokes the old one it created, and only that one. ' : 'Your imported certificate is not revoked. ')
            : 'Hangar creates one Apple Development certificate for your team through your App Store Connect key, '
              + 'and keeps it encrypted on this server. VM builds sign development archives with it. ')
            + 'It doesn’t affect your live apps, your other certificates or distribution signing, and Hangar creates '
            + 'no other until it is within 30 days of expiring.',
          confirmLabel: renewing ? 'Renew' : 'Create Certificate',
        });
        if (!confirmed) return;
        let result;
        try {
          result = await withBusy(control, renewing ? 'Renewing…' : 'Creating…', () => api.post('/signing/certificate'));
        } catch (error) {
          toast(error.message, 'error');
          return;
        }
        status = result.status;
        render();
        toast(renewing ? 'Renewed the signing certificate' : 'Created Hangar’s signing certificate', 'success');
        if (result.revokeProblem) toast(result.revokeProblem, 'error');
        focusFirst();
      },
    });
    return control;
  }

  function removeButton() {
    const control = button('Remove', {
      kind: 'plain-destructive', class: 'button button-plain-destructive',
      onClick: async () => {
        const confirmed = await confirm({
          title: `Remove the ${kind.name}?`,
          message: kind.removal(status.identity),
          confirmLabel: 'Remove',
          destructive: true,
        });
        if (!confirmed) return;
        try {
          control.disabled = true;
          status = await api.del(kind.path);
        } catch (error) {
          toast(error.message, 'error');
          if (control.isConnected) control.disabled = false;
          return;
        }
        render();
        toast(`Removed the ${kind.name}`, 'success');
        focusFirst();
      },
    });
    return control;
  }

  /** A .p12 and its password; the server checks both and packs the identity under a password of its own. */
  function importForm() {
    let file = null; // { name, base64 }
    const fileInput = h('input', {
      class: 'visually-hidden', type: 'file', accept: '.p12,.pfx,application/x-pkcs12',
      onChange: () => read(fileInput.files?.[0]),
    });
    const title = h('span', { class: 'drop-zone-title' }, 'Drop your .p12 here');
    const detail = h('span', { class: 'drop-zone-detail' }, 'or click to choose the file');
    const zone = h('label', { class: 'drop-zone' }, fileInput, title, detail);
    const password = h('input', {
      class: 'input', type: 'password', autocomplete: 'off', spellcheck: 'false', 'data-1p-ignore': true,
      'data-lpignore': 'true',
      onKeydown: (event) => {
        if (event.key === 'Enter' && !event.isComposing) {
          event.preventDefault();
          save.click();
        }
      },
    });
    const message = h('div');

    function read(chosen) {
      if (!chosen) return;
      const reader = new FileReader();
      reader.addEventListener('load', () => {
        const bytes = new Uint8Array(reader.result);
        let binary = '';
        for (let i = 0; i < bytes.length; i += 0x8000) binary += String.fromCharCode(...bytes.subarray(i, i + 0x8000));
        file = { name: chosen.name, base64: btoa(binary) };
        replaceChildren(title, chosen.name);
        replaceChildren(detail, 'Click to choose another file');
        password.focus();
      });
      reader.addEventListener('error', () => toast(`${chosen.name} could not be read.`, 'error'));
      reader.readAsArrayBuffer(chosen);
    }
    zone.addEventListener('dragover', (event) => {
      event.preventDefault();
      zone.classList.add('drop-zone-over');
    });
    zone.addEventListener('dragleave', () => zone.classList.remove('drop-zone-over'));
    zone.addEventListener('drop', (event) => {
      event.preventDefault();
      zone.classList.remove('drop-zone-over');
      read(event.dataTransfer?.files?.[0]);
    });

    const save = button('Import', {
      kind: 'primary',
      onClick: async () => {
        if (!file) {
          toast('Choose the .p12 file first.', 'error');
          return;
        }
        replaceChildren(message);
        try {
          status = await withBusy(save, 'Checking…', () => api.post(
            `${kind.path}/import`, { p12: file.base64, password: password.value }, { timeoutMs: IMPORT_TIMEOUT_MS }));
        } catch (error) {
          replaceChildren(message, problem(error.message));
          return;
        }
        password.value = '';
        importing = false;
        render();
        toast(`Imported the ${kind.name}`, 'success');
        focusFirst();
      },
    });
    const cancel = button('Cancel', {
      kind: 'plain', class: 'button button-plain',
      onClick: () => { importing = false; render(); focusFirst(); },
    });
    return h('div', { class: 'form' },
      h('p', { class: 'card-detail' }, kind.exportFrom),
      zone,
      field({ label: '.p12 password', hint: 'The password you chose when you exported it. Hangar doesn’t keep it.', control: password }),
      message,
      h('div', { class: 'card-actions' }, cancel, save));
  }

  load();
  return { element, render, load };
}
