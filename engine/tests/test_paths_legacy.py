from difflx import paths


def test_moves_the_old_data_folder_once(tmp_path):
    old, new = tmp_path / "dMLX", tmp_path / "diffLX"
    (old / "results").mkdir(parents=True)
    (old / "app.sqlite").write_text("db")
    paths._move_legacy_home(old, new)
    assert (new / "app.sqlite").read_text() == "db" and not old.exists()

    old.mkdir()
    paths._move_legacy_home(old, new)
    assert old.exists(), "an existing diffLX folder is kept"
