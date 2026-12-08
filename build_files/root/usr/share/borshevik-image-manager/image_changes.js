// What two deployments differ in beyond their packages: Borshevik's pull requests and
// the extensions, from the files every image carries under /usr/share/borshevik/.
// Each image holds its whole state, so the difference is worked out here, between
// whichever two images a machine has. No GTK in it.

import GLib from 'gi://GLib';

const DATA_DIR = 'usr/share/borshevik';
const PULL_REQUESTS = 'pull-requests.json';
const EXTENSIONS = 'extensions.json';

// The directory a deployment's tree is checked out in, from its entry in
// `rpm-ostree status --json`; readable by any user.
export function deploymentRoot(deployment) {
  const { osname, checksum, serial } = deployment ?? {};
  if (!osname || !checksum || serial === undefined || serial === null)
    return null;
  return `/ostree/deploy/${osname}/deploy/${checksum}.${serial}`;
}

function readJson(root, name) {
  if (!root)
    return null;
  try {
    const [ok, bytes] = GLib.file_get_contents(GLib.build_filenamev([root, DATA_DIR, name]));
    return ok ? JSON.parse(new TextDecoder().decode(bytes)) : null;
  } catch (e) {
    return null;
  }
}

function pullRequestsOf(root) {
  const json = readJson(root, PULL_REQUESTS);
  if (!json || typeof json.repository !== 'string' || !Array.isArray(json.pull_requests))
    return null;
  const list = json.pull_requests
    .filter(p => Number.isInteger(p?.number))
    .map(p => ({
      number: p.number,
      title: typeof p.title === 'string' ? p.title : '',
      url: `${json.repository}/pull/${p.number}`
    }));
  return list;
}

function extensionsOf(root) {
  const json = readJson(root, EXTENSIONS);
  if (!Array.isArray(json))
    return null;
  const byRepo = new Map();
  for (const e of json) {
    if (typeof e?.repo !== 'string' || typeof e?.ref !== 'string')
      continue;
    const names = (Array.isArray(e.extensions) ? e.extensions : [])
      .map(x => x?.name || x?.uuid)
      .filter(Boolean);
    byRepo.set(e.repo, { repo: e.repo, ref: e.ref, name: names.join(', ') || e.repo.split('/').pop() });
  }
  return byRepo;
}

// The page showing what changed in a repository between two refs; the repository
// itself when one side is missing or the host is neither GitHub nor GitLab.
export function compareUrl(repo, from, to) {
  if (!from || !to)
    return repo;
  let host = '';
  try {
    host = GLib.Uri.parse(repo, GLib.UriFlags.NONE).get_host() ?? '';
  } catch (e) {
    return repo;
  }
  if (host === 'github.com')
    return `${repo}/compare/${from}...${to}`;
  if (host === 'gitlab.com' || host.startsWith('gitlab.'))
    return `${repo}/-/compare/${from}...${to}`;
  return repo;
}

// From one deployment root to another:
//   pullRequests: { added: [...], removed: [...] } — each { number, title, url } — or null
//   extensions:   [{ repo, name, from, to, url }], `from`/`to` null when absent — or null
// Either is null when either image lacks its file or it does not parse: nothing can be
// said then, and an empty list would read as no change.
export function imageChanges(fromRoot, toRoot) {
  let pullRequests = null;
  const fromPrs = pullRequestsOf(fromRoot);
  const toPrs = pullRequestsOf(toRoot);
  if (fromPrs && toPrs) {
    const had = new Set(fromPrs.map(p => p.number));
    const has = new Set(toPrs.map(p => p.number));
    pullRequests = {
      added: toPrs.filter(p => !had.has(p.number)),
      removed: fromPrs.filter(p => !has.has(p.number))
    };
  }

  let extensions = null;
  const fromExts = extensionsOf(fromRoot);
  const toExts = extensionsOf(toRoot);
  if (fromExts && toExts) {
    extensions = [];
    for (const repo of new Set([...fromExts.keys(), ...toExts.keys()])) {
      const a = fromExts.get(repo) ?? null;
      const b = toExts.get(repo) ?? null;
      if (a && b && a.ref === b.ref)
        continue;
      extensions.push({
        repo,
        name: (b ?? a).name,
        from: a?.ref ?? null,
        to: b?.ref ?? null,
        url: compareUrl(repo, a?.ref, b?.ref)
      });
    }
    extensions.sort((x, y) => x.name.localeCompare(y.name));
  }

  return { pullRequests, extensions };
}
