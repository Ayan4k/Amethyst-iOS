import pathlib
src = pathlib.Path(__file__).resolve().parents[1] / "Natives/installer/modpack/InstalledModsManager.m"
text = src.read_text()

def test_install_scopes_to_requested_mod():
    assert "BOOL scopedToRequested = requested.count > 0;" in text
    assert "for (NSDictionary *entry in autoResolve && !scopedToRequested ? entries : @[])" in text

def test_manual_resolve_still_covers_all_enabled():
    # No requested mod = explicit Resolve dependencies action = seed all enabled.
    assert "scopedToRequested ? @\"requested mod only\" : @\"all enabled mods\"" in text

def test_errors_show_names_not_raw_ids():
    assert "IMProjectName(entries, provider, project)" in text
    assert 'IMError(@"mods.installed.unresolved", project)' not in text
    assert 'IMError(@"mods.installed.conflict", project)' not in text
    assert 'IMError(@"mods.installed.unresolved", pin)' not in text

def test_auto_resolve_switch_unchanged():
    assert 'filters[@"autoResolveDependencies"]' in text
