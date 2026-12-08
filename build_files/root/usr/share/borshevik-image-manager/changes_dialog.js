import Adw from 'gi://Adw';
import Gdk from 'gi://Gdk';
import GLib from 'gi://GLib';
import Gtk from 'gi://Gtk';
import GObject from 'gi://GObject';

import { PkgChange, runPackageDiff } from './rpm_ostree.js';
import { imageChanges } from './image_changes.js';

// Package groups in the order they are shown, each with its i18n key.
const PACKAGE_SECTIONS = [
  [PkgChange.UPGRADED, 'changes_upgraded'],
  [PkgChange.ADDED, 'changes_added'],
  [PkgChange.REMOVED, 'changes_removed'],
  [PkgChange.DOWNGRADED, 'changes_downgraded']
];

// A rounded search entry with room inside it, and the list starting right under
// it rather than below the page's usual top margin.
const CSS = `
entry.changes-search {
  border-radius: 9999px;
  min-height: 40px;
  padding-left: 14px;
  padding-right: 14px;
}
.changes-dialog preferencespage > scrolledwindow > viewport > clamp > box {
  margin-top: 6px;
}
`;

let _cssInstalled = false;
function _installCss() {
  if (_cssInstalled)
    return;
  const provider = new Gtk.CssProvider();
  provider.load_from_string(CSS);
  Gtk.StyleContext.add_provider_for_display(Gdk.Display.get_default(), provider, Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION);
  _cssInstalled = true;
}

// What the dialog showed for each pair of deployment commits, for as long as the
// app runs: two commits name their content exactly, so a result never goes stale.
const _cache = new Map();

function _loadChanges({ fromCommit, toCommit, fromRoot, toRoot }) {
  const key = `${fromCommit}:${toCommit}`;
  if (!_cache.has(key)) {
    const promise = (async () => {
      const packages = await runPackageDiff(fromCommit, toCommit);
      return { packages, ...imageChanges(fromRoot, toRoot) };
    })();
    // A failure is not kept, so the next opening tries again.
    promise.catch(() => _cache.delete(key));
    _cache.set(key, promise);
  }
  return _cache.get(key);
}

// A commit is shown by its first seven characters, a tag as it is.
function _shortRef(ref) {
  return /^[0-9a-f]{40}$/.test(ref ?? '') ? ref.slice(0, 7) : ref;
}

function _fromTo(from, to) {
  if (from && to)
    return `${from} → ${to}`;
  return to ?? from ?? '';
}

// What a downloaded update changes against the running system: Borshevik's pull
// requests, the extensions and the packages, filtered by the search entry under
// the header.
export const ChangesDialog = GObject.registerClass(
class ChangesDialog extends Adw.Dialog {
  constructor({ i18n, fromCommit, toCommit, fromRoot, toRoot }) {
    super({
      title: i18n.t('changes_title'),
      content_width: 480,
      content_height: 600
    });
    this._i18n = i18n;
    this._sections = [];
    _installCss();
    this.add_css_class('changes-dialog');

    const toolbar = new Adw.ToolbarView();
    toolbar.add_top_bar(new Adw.HeaderBar());

    this._search = new Gtk.SearchEntry({
      placeholder_text: i18n.t('changes_search'),
      hexpand: true,
      sensitive: false
    });
    this._search.add_css_class('changes-search');
    this._search.connect('search-changed', () => this._applyFilter());
    const searchBox = new Gtk.Box({ margin_start: 12, margin_end: 12, margin_top: 6 });
    searchBox.append(this._search);
    toolbar.add_top_bar(searchBox);

    this._stack = new Gtk.Stack({ transition_type: Gtk.StackTransitionType.CROSSFADE });
    this._stack.add_named(new Adw.Spinner({ halign: Gtk.Align.CENTER, valign: Gtk.Align.CENTER, width_request: 32, height_request: 32 }), 'loading');
    this._stack.add_named(new Adw.StatusPage({ icon_name: 'edit-find-symbolic', title: i18n.t('changes_not_found') }), 'not-found');
    this._stack.set_visible_child_name('loading');

    toolbar.set_content(this._stack);
    this.set_child(toolbar);

    this._load({ fromCommit, toCommit, fromRoot, toRoot });
  }

  async _load(args) {
    let changes;
    try {
      changes = await _loadChanges(args);
    } catch (e) {
      logError(e, 'rpm-ostree db diff failed');
      // The status page reads its description as Pango markup.
      const message = e?.message ?? String(e);
      this._showStatus('dialog-error-symbolic', this._i18n.t('changes_failed'), GLib.markup_escape_text(message, -1));
      return;
    }

    const page = new Adw.PreferencesPage();

    const prs = changes.pullRequests;
    if (prs) {
      const prRow = p => ({ title: p.title || `#${p.number}`, subtitle: `#${p.number}`, url: p.url });
      this._addSection(page, 'changes_pull_requests', prs.added.map(prRow));
      this._addSection(page, 'changes_pull_requests_removed', prs.removed.map(prRow));
    }

    if (changes.extensions) {
      this._addSection(page, 'changes_extensions', changes.extensions.map(e => ({
        title: e.name,
        subtitle: _fromTo(_shortRef(e.from), _shortRef(e.to)),
        url: e.url
      })));
    }

    for (const [change, key] of PACKAGE_SECTIONS) {
      this._addSection(page, key, changes.packages
        .filter(c => c.change === change)
        .map(c => ({ title: c.name, subtitle: _fromTo(c.from, c.to) })));
    }

    if (!this._sections.length) {
      this._showStatus('emblem-ok-symbolic', this._i18n.t('changes_none'), '');
      return;
    }

    this._stack.add_named(page, 'list');

    // Typing anywhere in the dialog goes to the search entry.
    this._search.set_key_capture_widget(this);
    this._search.sensitive = true;
    this._applyFilter();
    this._search.grab_focus();
  }

  // One group of rows; a row with a url opens it in the browser.
  _addSection(page, key, items) {
    if (!items.length)
      return;
    const group = new Adw.PreferencesGroup();
    const rows = [];
    for (const item of items) {
      // Titles come from package names, extensions and pull requests: never markup.
      const row = new Adw.ActionRow({
        title: item.title,
        subtitle: item.subtitle,
        use_markup: false,
        activatable: Boolean(item.url)
      });
      if (item.url) {
        row.add_suffix(new Gtk.Image({ icon_name: 'adw-external-link-symbolic' }));
        row.connect('activated', () => this._open(item.url));
      }
      group.add(row);
      rows.push({ row, text: item.title.toLowerCase() });
    }
    page.add(group);
    this._sections.push({ group, key, rows });
  }

  _open(uri) {
    const launcher = new Gtk.UriLauncher({ uri });
    launcher.launch(this.get_root(), null, (l, res) => {
      try {
        l.launch_finish(res);
      } catch (e) {
        logError(e, `Could not open ${uri}`);
      }
    });
  }

  _applyFilter() {
    if (!this._sections.length)
      return;
    const query = this._search.get_text().trim().toLowerCase();
    let total = 0;
    for (const { group, key, rows } of this._sections) {
      let shown = 0;
      for (const { row, text } of rows) {
        const match = !query || text.includes(query);
        row.visible = match;
        if (match)
          shown++;
      }
      group.visible = shown > 0;
      group.title = `${this._i18n.t(key)} (${shown})`;
      total += shown;
    }
    this._stack.set_visible_child_name(total ? 'list' : 'not-found');
  }

  _showStatus(icon, title, description) {
    const status = new Adw.StatusPage({ icon_name: icon, title, description });
    this._stack.add_named(status, 'status');
    this._stack.set_visible_child_name('status');
  }
});
