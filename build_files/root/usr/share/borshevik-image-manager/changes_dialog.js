import Adw from 'gi://Adw';
import Gdk from 'gi://Gdk';
import GLib from 'gi://GLib';
import Gtk from 'gi://Gtk';
import GObject from 'gi://GObject';

import { PkgChange, runPackageDiff } from './rpm_ostree.js';

// Sections in the order they are shown, each with its i18n key.
const SECTIONS = [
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

// The packages a downloaded update changes against the running system: the
// rpm-ostree package diff of the booted deployment's commit and the staged one's,
// filtered by package name from the search entry under the header.
export const ChangesDialog = GObject.registerClass(
class ChangesDialog extends Adw.Dialog {
  constructor({ i18n, fromCommit, toCommit }) {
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

    this._load(fromCommit, toCommit);
  }

  async _load(fromCommit, toCommit) {
    let changes;
    try {
      changes = await runPackageDiff(fromCommit, toCommit);
    } catch (e) {
      logError(e, 'rpm-ostree db diff failed');
      // The status page reads its description as Pango markup.
      const message = e?.message ?? String(e);
      this._showStatus('dialog-error-symbolic', this._i18n.t('changes_failed'), GLib.markup_escape_text(message, -1));
      return;
    }

    if (!changes.length) {
      this._showStatus('emblem-ok-symbolic', this._i18n.t('changes_none'), '');
      return;
    }

    const page = new Adw.PreferencesPage();
    for (const [change, key] of SECTIONS) {
      const items = changes.filter(c => c.change === change);
      if (!items.length)
        continue;
      const group = new Adw.PreferencesGroup();
      const rows = [];
      for (const c of items) {
        let subtitle;
        if (change === PkgChange.ADDED)
          subtitle = c.to;
        else if (change === PkgChange.REMOVED)
          subtitle = c.from;
        else
          subtitle = `${c.from} → ${c.to}`;
        const row = new Adw.ActionRow({ title: c.name, subtitle, activatable: false });
        group.add(row);
        rows.push({ row, name: c.name.toLowerCase() });
      }
      page.add(group);
      this._sections.push({ group, key, rows });
    }
    this._stack.add_named(page, 'list');

    // Typing anywhere in the dialog goes to the search entry.
    this._search.set_key_capture_widget(this);
    this._search.sensitive = true;
    this._applyFilter();
    this._search.grab_focus();
  }

  _applyFilter() {
    if (!this._sections.length)
      return;
    const query = this._search.get_text().trim().toLowerCase();
    let total = 0;
    for (const { group, key, rows } of this._sections) {
      let shown = 0;
      for (const { row, name } of rows) {
        const match = !query || name.includes(query);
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
