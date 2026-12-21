// The two certificates Hangar can keep (Settings › Signing): the Apple Development one VM builds sign archives with,
// and the owner's Developer ID one for Macs without their own. Where each one's routes are, what its card says and
// which certificates in the Macs' keychains it offers. No imports, so the tests run it in JXA.

const DAY = 86_400_000;
const dayFormat = new Intl.DateTimeFormat('en', { year: 'numeric', month: 'short', day: 'numeric' });

/** "Nov 6, 2027". */
function certificateDay(value) {
  return dayFormat.format(new Date(value));
}

const signingKinds = {
  development: {
    title: 'VM Builds',
    path: '/signing',
    keychainPath: '/signing/keychain',
    importKind: 'development',
    reported: 'developmentIdentities',
    // Hangar can create this one at Apple, and renew it.
    creates: true,
    name: 'certificate for VM builds',
    empty: 'VM builds need an Apple Development certificate to sign archives, and wait until Hangar has one. '
      + 'Create it here once, or import one you already have.',
    importCommand: 'hangar signing import --keychain',
    withoutTeamKey: 'Creating a certificate needs a team App Store Connect key (with an Issuer ID). You can still import '
      + 'a .p12 you have.',
    exportFrom: 'Export your Apple Development certificate with its private key from Keychain Access as a .p12. '
      + 'Hangar creates nothing at Apple when you import one.',
    removal: (identity) => 'Hangar deletes its stored copy, and VM archives wait until there is another. The certificate '
      + `is not revoked: it stays valid at Apple until ${certificateDay(identity.expiresAt)}. Revoke it in the Apple `
      + 'Developer website if you no longer need it.',
    note(status, teamKey) {
      if (status.state === 'active') {
        const opens = certificateDay(new Date(status.identity.expiresAt) - 30 * DAY);
        return `Renewal opens 30 days before it expires, on ${opens}.`;
      }
      if (!teamKey) return 'Renewing needs a team App Store Connect key. You can also remove this one and import another .p12.';
      if (!status.canCreate) return status.createBlockedReason;
      return status.state === 'expired' ? 'VM archives wait until it is renewed or replaced.' : null;
    },
  },
  developerID: {
    title: 'Developer ID',
    path: '/signing/developer-id',
    keychainPath: '/signing/keychain?kind=developer-id',
    importKind: 'developer-id',
    reported: 'developerIDIdentities',
    creates: false,
    name: 'Developer ID certificate',
    empty: 'Apps you share outside the App Store are signed with a Developer ID certificate. Import yours once and '
      + 'every Mac in Hangar can sign with it.',
    importCommand: 'hangar signing developer-id import --keychain',
    // Workers ask for it only when they export with a team key.
    withoutTeamKey: 'Hangar uses this certificate only with a team App Store Connect key (with an Issuer ID). Without '
      + 'one, the Apple account in each Mac’s Xcode signs Developer ID apps.',
    exportFrom: 'Export your Developer ID Application certificate with its private key from Keychain Access as a .p12.',
    removal: () => 'Hangar deletes its stored copy. Developer ID builds then run only on Macs with their own '
      + 'certificate. This one is not revoked at Apple, and apps you signed with it keep working.',
    note(status, teamKey) {
      if (!teamKey) return this.withoutTeamKey;
      switch (status.state) {
        case 'expired': return 'Developer ID builds run only on Macs with their own certificate until you import a new '
          + 'one. Remove this one first.';
        case 'expiring': return 'Hangar can’t renew this one. Remove it and import a new one before it expires.';
        default: return 'A Mac without its own Developer ID certificate gets this one for the export, and it is '
          + 'deleted from that Mac right after.';
      }
    },
  },
};

/**
 * The certificates of `kind` in the keychains Hangar can reach, each once, as `{ identity, source }`: the server Mac's
 * own first (`local`; source null, exported there at once), then those each machine's worker reports, which exports it.
 */
function foundCertificates(kind, local, machines) {
  const all = [
    ...local.map((identity) => ({ identity, source: null })),
    ...machines.flatMap((machine) => (machine.report?.[kind.reported] ?? []).map((identity) => ({ identity, source: machine }))),
  ];
  const seen = new Set();
  return all.filter(({ identity }) => !seen.has(identity.sha1) && seen.add(identity.sha1));
}

export { certificateDay, foundCertificates, signingKinds };
