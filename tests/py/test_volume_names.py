"""A Compose volume key resolves to exactly the Docker volume Compose means
(`docker compose config` -> .volumes.<key>.name), never to another stack's
volume that merely ends in the same key."""

import json
import subprocess
from pathlib import Path

import pytest

from kedge import restore
from kedge.checksums import checksum_directory, compute_backup_checksums
from kedge.collect import collect_volumes, write_metadata
from kedge.discovery import build_discover_report, format_discover_report
from kedge.errors import KedgeError

FOREIGN = "drayve_authentik_pg_data"
OWN = "zammad_pg_data"


def _config(name=OWN, key="pg_data", **extra):
    return {"name": "zammad", "services": {}, "volumes": {key: {"name": name, **extra}}}


@pytest.fixture
def docker(monkeypatch, tmp_path):
    """Fake docker CLI: `volumes` is what `docker volume ls` lists, in order;
    each volume's mountpoint is a real directory below tmp_path."""

    class Docker:
        volumes: list[str] = []
        mounted: list[str] = []
        root = tmp_path / "docker-volumes"

        def add(self, *names):
            self.volumes = [*self.volumes, *names]
            for name in names:
                (self.root / name).mkdir(parents=True)
                (self.root / name / "owner.txt").write_text(name)

    fake = Docker()
    real_run = subprocess.run

    def fake_run(cmd, **kwargs):
        cmd = list(cmd)
        if cmd[:3] == ["docker", "volume", "ls"]:
            return subprocess.CompletedProcess(cmd, 0, stdout="".join(f"{v}\n" for v in fake.volumes), stderr="")
        if cmd[:3] == ["docker", "volume", "inspect"]:
            if cmd[-1] not in fake.volumes:
                return subprocess.CompletedProcess(cmd, 1, stdout="", stderr="no such volume")
            return subprocess.CompletedProcess(cmd, 0, stdout=f"{fake.root / cmd[-1]}\n", stderr="")
        if cmd[:3] == ["docker", "volume", "create"]:
            if cmd[-1] not in fake.volumes:
                fake.volumes = [*fake.volumes, cmd[-1]]
                (fake.root / cmd[-1]).mkdir(parents=True)
            return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")
        if cmd[:2] == ["docker", "ps"]:
            hit = any(cmd[-1] == f"volume={v}" for v in fake.mounted)
            return subprocess.CompletedProcess(cmd, 0, stdout="abc\n" if hit else "", stderr="")
        if cmd[0] == "docker":
            return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")
        return real_run(cmd, **kwargs)

    monkeypatch.setattr(subprocess, "run", fake_run)
    return fake


def _mapping(config, tmp_path):
    target = tmp_path / "meta"
    target.mkdir()
    write_metadata(tmp_path, config, ["docker", "compose"], target)
    return json.loads((target / "meta.json").read_text())["volume_mapping"]


# --- backup side -----------------------------------------------------------

def test_metadata_maps_own_volume_not_first_suffix_match(docker, tmp_path):
    docker.add(FOREIGN, OWN)
    assert _mapping(_config(), tmp_path)["pg_data"] == "zammad_pg_data"


def test_collect_backs_up_own_volume_not_first_suffix_match(docker, tmp_path):
    docker.add(FOREIGN, OWN)
    paths = collect_volumes(_config(), tmp_path / "volmap", [])
    assert [Path(p).name for p in paths] == ["zammad_pg_data"]


def test_checksums_cover_own_volume_not_first_suffix_match(docker, tmp_path):
    docker.add(FOREIGN, OWN)
    checksums = compute_backup_checksums(_config(), tmp_path / "volmap", [])
    assert checksums["pg_data"] == checksum_directory(docker.root / OWN)


def test_discover_reports_own_volume_not_first_suffix_match(docker, tmp_path):
    docker.add(FOREIGN, OWN)
    report = build_discover_report(tmp_path, _config(), [], [], [], [])
    assert report["volumes"][0]["resolved"] == "zammad_pg_data"


def test_only_foreign_volume_is_no_match_and_warns(docker, tmp_path, capsys):
    docker.add(FOREIGN)
    assert collect_volumes(_config(), tmp_path / "volmap", []) == []
    out = capsys.readouterr().out
    assert "Volume 'pg_data' (expected Docker volume 'zammad_pg_data') not found" in out
    assert _mapping(_config(), tmp_path) == {}
    assert compute_backup_checksums(_config(), tmp_path / "volmap", []) == {}
    report = format_discover_report(build_discover_report(tmp_path, _config(), [], [], [], []))
    assert "pg_data  -> NOT FOUND (expected zammad_pg_data)" in report


@pytest.mark.parametrize(
    "config",
    [_config("my-own-db"), _config("shared_pg", external=True), _config("pg_data", external=True)],
    ids=["custom-name", "external-with-name", "external-by-key"],
)
def test_custom_and_external_names(docker, tmp_path, config):
    docker.add(FOREIGN, OWN, "my-own-db", "shared_pg", "pg_data")
    expected = config["volumes"]["pg_data"]["name"]
    assert _mapping(config, tmp_path)["pg_data"] == expected


def test_config_without_name_is_no_match(docker, tmp_path):
    docker.add(FOREIGN, "pg_data")
    assert _mapping({"volumes": {"pg_data": None}}, tmp_path) == {}


# --- restore side: snapshots taken before the fix may record a foreign name --

META = {"stack_dir": "/opt/zammad", "volume_mapping": {"pg_data": FOREIGN}, "volume_paths": {"pg_data": "/snap/vol"}}


@pytest.fixture
def run_restore(monkeypatch, tmp_path):
    """cmd_restore against a hand-built snapshot; restic and the stack start
    are stubbed, everything between them is real."""

    def fake_restic(cfg, snapshot_id, staging_dir):
        root = Path(staging_dir) / "staging" / "zammad"
        root.mkdir(parents=True)
        (root / "meta.json").write_text(json.dumps(run.meta))
        vol = Path(staging_dir) / "snap" / "vol"
        vol.mkdir(parents=True)
        (vol / "owner.txt").write_text("from-snapshot")

    class Cfg:
        restic_repository = "/repo"

    def run(config, **kwargs):
        monkeypatch.setattr(restore, "compose_config", lambda target, cmd: config)
        restore.cmd_restore(Cfg(), tmp_path / "zammad", **kwargs)

    run.meta = META
    monkeypatch.setattr(restore.restic, "restore", fake_restic)
    monkeypatch.setattr(restore, "_check_restore_prereqs", lambda cfg: ["docker", "compose"])
    monkeypatch.setattr(restore.time, "sleep", lambda s: None)
    return run


def _owner(docker, vol):
    return (docker.root / vol / "owner.txt").read_text()


@pytest.mark.parametrize("force_live", [False, True])
def test_restore_refuses_existing_foreign_volume(docker, run_restore, force_live):
    docker.add(FOREIGN)
    with pytest.raises(KedgeError, match="drayve_authentik_pg_data.*zammad_pg_data.*--verify"):
        run_restore(_config(), force_live=force_live)
    assert _owner(docker, FOREIGN) == FOREIGN


def test_restore_verify_still_reads_old_snapshot(docker, run_restore):
    docker.add(FOREIGN)
    run_restore(_config(), verify_only=True)
    assert _owner(docker, FOREIGN) == FOREIGN
    assert _owner(docker, f"{FOREIGN}_restoretest") == "from-snapshot"


def test_restore_warns_when_recorded_volume_is_unused_by_stack(docker, run_restore, capsys):
    run_restore(_config())
    out = capsys.readouterr().out
    assert "'drayve_authentik_pg_data'" in out and "'zammad_pg_data'" in out
    assert _owner(docker, FOREIGN) == "from-snapshot"


def test_restore_overwrites_own_existing_volume(docker, run_restore):
    docker.add(OWN)
    run_restore.meta = {**META, "volume_mapping": {"pg_data": OWN}}
    run_restore(_config())
    assert _owner(docker, OWN) == "from-snapshot"


def test_restore_unknown_compose_name_needs_force_live(docker, run_restore):
    docker.add(FOREIGN)
    with pytest.raises(KedgeError, match="--force-live"):
        run_restore({})
    assert _owner(docker, FOREIGN) == FOREIGN
    run_restore({}, force_live=True)
    assert _owner(docker, FOREIGN) == "from-snapshot"
