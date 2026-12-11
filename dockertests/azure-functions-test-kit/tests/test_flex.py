"""Tests for Flex image selection and local package staging."""
import subprocess
import tarfile
import zipfile
from pathlib import Path

import pytest
import requests

from azure_functions_test_kit import FlexConsumptionTestEnvironment, FunctionsContainerController
from azure_functions_test_kit.controllers import functions_container_controller


def staging_command(args):
    if args[1] == "inspect":
        return "inspect"
    command = args[args.index("flex-test") + 1]
    return command


def staging_output(args):
    command = staging_command(args)
    if command == "inspect":
        return b"[]"
    if command == "readlink":
        return b"/home/site/wwwroot\n"
    if command == "id":
        return b"0\n"
    if command == "stat":
        return b"1654:1654\n"
    return b""


def staging_controller():
    controller = FunctionsContainerController(site_name="flex-test")
    controller._container_name = "flex-test"
    controller._container_id = "flex-test"
    controller._spawned_container = True
    controller._standard_flex_container = True
    return controller


@pytest.mark.parametrize(("version", "os_type"), [
    ("8", "noble"), ("11", "bookworm"), ("17", "bookworm"),
    ("21", "bookworm"), ("25", "noble"),
])
def test_java_flex_image_selection(monkeypatch, version, os_type):
    urls = []
    controller = FunctionsContainerController(runtime="java", runtime_version=version)
    monkeypatch.setattr(FunctionsContainerController, "_mesh_images", {})

    def get(url, timeout):
        urls.append(url)
        response = requests.Response()
        response.status_code = 200
        response._content = (
            '{"tags":["4.99.2-0-java' + version + '","4.100.1-0-java' + version +
            '","4.101.1-0-java' + version + '-upgrade","4.100.1-0-java99"]}'
        ).encode()
        return response

    monkeypatch.setattr(functions_container_controller.requests, "get", get)
    image = controller._find_latest_mesh_image("4", version)

    assert urls == [f"https://mcr.microsoft.com/v2/azure-functions/{os_type}/flexconsumption/tags/list"]
    assert image == f"mcr.microsoft.com/azure-functions/{os_type}/flexconsumption:4.100.1-0-java{version}"


@pytest.mark.parametrize(("version", "os_type"), [("3.13", "bookworm"), ("3.14", "noble")])
def test_python_flex_image_selection(monkeypatch, version, os_type):
    controller = FunctionsContainerController(runtime="python", runtime_version=version)
    monkeypatch.setattr(FunctionsContainerController, "_mesh_images", {})

    def get(url, timeout):
        assert url == f"https://mcr.microsoft.com/v2/azure-functions/{os_type}/flexconsumption/tags/list"
        response = requests.Response()
        response.status_code = 200
        response._content = ('{"tags":["4.100.1-0-python' + version + '"]}').encode()
        return response

    monkeypatch.setattr(functions_container_controller.requests, "get", get)
    assert controller._find_latest_mesh_image("4", version) == (
        f"mcr.microsoft.com/azure-functions/{os_type}/flexconsumption:4.100.1-0-python{version}"
    )


def test_default_apps_directory_matches_packager(monkeypatch):
    monkeypatch.delenv("FUNCTIONS_TEST_APPS_DIR", raising=False)
    environment = FlexConsumptionTestEnvironment()
    assert environment.apps_directory == Path("app-packages")


def test_flex_startup_settings_and_custom_image(monkeypatch):
    commands = []

    def run(args, **kwargs):
        commands.append(args)
        output = b"a" * 64 if args[1] == "run" else b"0.0.0.0:12345\n"
        return subprocess.CompletedProcess(args, 0, stdout=output, stderr=b"")

    monkeypatch.setattr(functions_container_controller.subprocess, "run", run)
    monkeypatch.setattr(functions_container_controller.time, "sleep", lambda _: None)
    monkeypatch.setenv("CUSTOM_IMAGE", "custom-flex-image")
    monkeypatch.delenv("FUNCTIONS_EXTENSIONBUNDLE_SOURCE_URI", raising=False)
    controller = FunctionsContainerController(site_name="flex-test")

    controller.spawn_container()

    args = commands[0]
    assert args[-1] == "custom-flex-image"
    assert "WEBSITE_SKU=FlexConsumption" in args
    assert "WEBSITE_SITE_NAME=flex-test" in args
    assert "WEBSITE_POD_NAME=flex-test" in args
    assert "LEGION_SERVICE_HOST=127.0.0.1" in args
    assert "CONTAINER_SPECIALIZATION_CONTEXT_MOUNT_PATH=/tmp" in args
    assert "--privileged" not in args
    assert "--device" not in args


def test_flex_startup_settings_allow_explicit_environment_override(monkeypatch):
    commands = []

    def run(args, **kwargs):
        commands.append(args)
        output = b"a" * 64 if args[1] == "run" else b"0.0.0.0:12345\n"
        return subprocess.CompletedProcess(args, 0, stdout=output, stderr=b"")

    monkeypatch.setattr(functions_container_controller.subprocess, "run", run)
    monkeypatch.setattr(functions_container_controller.time, "sleep", lambda _: None)
    controller = FunctionsContainerController(site_name="flex-test")
    controller.spawn_container(image="custom-flex-image", env={"LEGION_SERVICE_HOST": "example"})

    args = commands[0]
    assert args.index("LEGION_SERVICE_HOST=127.0.0.1") < args.index("LEGION_SERVICE_HOST=example")


def test_package_staged_before_assignment(monkeypatch, tmp_path):
    package = tmp_path / "app.zip"
    with zipfile.ZipFile(package, "w") as archive:
        for name, content in [("host.json", '{"version":"2.0"}'),
                              ("function/function.json", "{}")]:
            entry = zipfile.ZipInfo(name)
            entry.create_system = 3
            entry.external_attr = 0o100644 << 16
            archive.writestr(entry, content)
    events = []
    controller = staging_controller()
    controller._ports = {"flex-test": "12345"}

    def run(args, **kwargs):
        command = staging_command(args)
        events.append(command)
        if command == "tar":
            with tarfile.open(fileobj=kwargs["stdin"], mode="r") as archive:
                assert archive.extractfile("host.json").read() == b'{"version":"2.0"}'
                assert archive.extractfile("function/function.json").read() == b"{}"
        return subprocess.CompletedProcess(args, 0, stdout=staging_output(args), stderr=b"")

    def send(request):
        events.append(request.url.rsplit("/", 1)[-1])
        response = requests.Response()
        response.status_code = 200
        return response

    monkeypatch.setattr(functions_container_controller.subprocess, "run", run)
    monkeypatch.setattr(controller, "send_request", send)
    env = {"AzureWebJobsStorage": "test-storage"}

    controller.assign_container(env=env, package_path=package)

    assert events == ["ping", "inspect", "mkdir", "readlink", "find", "id", "id", "stat",
                      "tar", "assign"]
    assert env == {"AzureWebJobsStorage": "test-storage"}


@pytest.mark.parametrize("failure", ["invalid", "inspect", "mkdir", "readlink", "find",
                                     "id", "stat", "owner", "tar"])
def test_package_staging_failure_prevents_assignment(monkeypatch, tmp_path, failure):
    package = tmp_path / "app.zip"
    if failure == "invalid":
        package.write_text("not a ZIP")
    else:
        with zipfile.ZipFile(package, "w") as archive:
            entry = zipfile.ZipInfo("host.json")
            entry.create_system = 3
            entry.external_attr = 0o100644 << 16
            archive.writestr(entry, "{}")
    events = []
    controller = staging_controller()
    controller._ports = {"flex-test": "12345"}

    def run(args, **kwargs):
        command = staging_command(args)
        events.append(command)
        output = b"invalid\n" if failure == "owner" and command == "stat" else staging_output(args)
        return subprocess.CompletedProcess(
            args, 1 if command == failure else 0,
            stdout=output, stderr=b"stage failed")

    def send(request):
        events.append(request.url.rsplit("/", 1)[-1])
        response = requests.Response()
        response.status_code = 200
        return response

    monkeypatch.setattr(functions_container_controller.subprocess, "run", run)
    monkeypatch.setattr(controller, "send_request", send)
    with pytest.raises(ValueError if failure == "invalid" else RuntimeError):
        controller.assign_container(package_path=package)
    assert "assign" not in events


@pytest.mark.parametrize("setting", ["SCM_RUN_FROM_PACKAGE", "WEBSITE_RUN_FROM_PACKAGE"])
def test_package_setting_requires_local_zip(setting):
    controller = FunctionsContainerController(site_name="flex-test")
    with pytest.raises(ValueError, match="requires a local ZIP"):
        controller.assign_container(env={setting: "https://example.com/app.zip"})


@pytest.mark.parametrize("external", [False, True])
def test_caller_managed_containers_can_assign_remote_packages(monkeypatch, external):
    requests_sent = []
    controller = FunctionsContainerController(
        site_name="external", container_url="http://localhost:12345" if external else None)

    def run(args, **kwargs):
        output = b"a" * 64 if args[1] == "run" else b"0.0.0.0:12345\n"
        return subprocess.CompletedProcess(args, 0, stdout=output, stderr=b"")

    def send(request):
        requests_sent.append(request.url)
        response = requests.Response()
        response.status_code = 200
        return response

    monkeypatch.setattr(functions_container_controller.subprocess, "run", run)
    monkeypatch.setattr(functions_container_controller.time, "sleep", lambda _: None)
    monkeypatch.setattr(controller, "send_request", send)
    if not external:
        controller.spawn_container(image="caller-image")
    controller.assign_container(env={"SCM_RUN_FROM_PACKAGE": "https://example.com/app.zip"})

    assert requests_sent == [
        "http://localhost:12345/admin/host/ping",
        "http://localhost:12345/admin/instance/assign",
    ]


def test_zip_permissions_and_symlinks_are_staged_with_container_owner(monkeypatch, tmp_path):
    package = tmp_path / "app.zip"
    executable = zipfile.ZipInfo("bin/probe")
    executable.create_system = 3
    executable.external_attr = 0o100755 << 16
    private = zipfile.ZipInfo("bin/private")
    private.create_system = 3
    private.external_attr = 0o100600 << 16
    symlink = zipfile.ZipInfo("bin/link")
    symlink.create_system = 3
    symlink.external_attr = 0o120777 << 16
    alias = zipfile.ZipInfo("alias")
    alias.create_system = 3
    alias.external_attr = 0o120777 << 16
    windows = zipfile.ZipInfo("windows.txt")
    windows.create_system = 0
    windows.external_attr = 0
    with zipfile.ZipFile(package, "w") as archive:
        archive.writestr("./", "")
        archive.writestr(executable, "#!/bin/sh\n")
        archive.writestr(private, "private")
        archive.writestr("root-private", "private")
        archive.writestr(symlink, "../root-private")
        archive.writestr(alias, "bin/link")
        archive.writestr(windows, "windows")

    commands = []

    def run(args, **kwargs):
        commands.append(args)
        if staging_command(args) == "tar":
            with tarfile.open(fileobj=kwargs["stdin"], mode="r") as archive:
                for name, mode in [("bin", 0o755), ("bin/probe", 0o755),
                                   ("bin/private", 0o600), ("windows.txt", 0o644)]:
                    member = archive.getmember(name)
                    assert (member.uid, member.gid, member.mode) == (1654, 1654, mode)
                link = archive.getmember("bin/link")
                assert link.issym() and link.linkname == "../root-private"
                alias = archive.getmember("alias")
                assert alias.issym() and alias.linkname == "bin/link"
        return subprocess.CompletedProcess(args, 0, stdout=staging_output(args), stderr=b"")

    monkeypatch.setattr(functions_container_controller.subprocess, "run", run)
    controller = staging_controller()
    controller._mount_package_in_container(package)

    assert not any(staging_command(command) == "chown" for command in commands)


def test_large_package_uses_one_archive_copy(monkeypatch, tmp_path):
    package = tmp_path / "large.zip"
    with zipfile.ZipFile(package, "w") as archive:
        for index in range(600):
            entry = zipfile.ZipInfo(f"files/{index:04d}-{'x' * 70}")
            entry.create_system = 3
            entry.external_attr = 0o100644 << 16
            archive.writestr(entry, "x")
    commands = []

    def run(args, **kwargs):
        commands.append(args)
        if staging_command(args) == "tar":
            with tarfile.open(fileobj=kwargs["stdin"], mode="r") as archive:
                assert len(archive.getmembers()) == 601
        return subprocess.CompletedProcess(args, 0, stdout=staging_output(args), stderr=b"")

    monkeypatch.setattr(functions_container_controller.subprocess, "run", run)
    controller = staging_controller()
    controller._mount_package_in_container(package)

    assert [staging_command(command) for command in commands].count("tar") == 1
    assert max(len(subprocess.list2cmdline(command)) for command in commands) < 1000


@pytest.mark.parametrize(("name", "target", "child"), [
    ("../escape", None, None),
    ("link", "../outside", None),
    ("link", "/etc/passwd", None),
    ("link", "inside", "link/file"),
])
def test_unsafe_zip_paths_are_rejected_before_copy(monkeypatch, tmp_path, name, target, child):
    package = tmp_path / "unsafe.zip"
    with zipfile.ZipFile(package, "w") as archive:
        entry = zipfile.ZipInfo(name)
        entry.create_system = 3
        entry.external_attr = (0o120777 if target else 0o100644) << 16
        archive.writestr(entry, target or "content")
        if child:
            archive.writestr(child, "content")

    commands = []

    def run(args, **kwargs):
        commands.append(args)
        return subprocess.CompletedProcess(args, 0, stdout=staging_output(args), stderr=b"")

    monkeypatch.setattr(functions_container_controller.subprocess, "run", run)
    controller = staging_controller()
    with pytest.raises(ValueError):
        controller._mount_package_in_container(package)
    assert not any(staging_command(command) == "tar" for command in commands)


@pytest.mark.parametrize("links", [
    [("a", "."), ("b", "a/../outside")],
    [("link", "missing")],
    [("a", "b"), ("b", "a")],
    [("link", "file/")],
    [(f"link{i}", f"link{i + 1}" if i < 40 else "file") for i in range(41)],
])
def test_unsafe_or_unresolved_symlink_chains_are_rejected(monkeypatch, tmp_path, links):
    package = tmp_path / "links.zip"
    with zipfile.ZipFile(package, "w") as archive:
        for name, target in links:
            entry = zipfile.ZipInfo(name)
            entry.create_system = 3
            entry.external_attr = 0o120777 << 16
            archive.writestr(entry, target)
        archive.writestr("file", "content")
    commands = []

    def run(args, **kwargs):
        commands.append(args)
        return subprocess.CompletedProcess(args, 0, stdout=staging_output(args), stderr=b"")

    monkeypatch.setattr(functions_container_controller.subprocess, "run", run)
    controller = staging_controller()
    with pytest.raises(ValueError):
        controller._mount_package_in_container(package)
    assert not any(staging_command(command) == "tar" for command in commands)


@pytest.mark.parametrize(("user", "group", "root_owner", "expected"), [
    ("0", "0", "1654:1654", (1654, 1654)),
    ("1654", "1654", "0:0", (1654, 1654)),
])
def test_staging_uses_container_owner(
        monkeypatch, tmp_path, user, group, root_owner, expected):
    package = tmp_path / "app.zip"
    with zipfile.ZipFile(package, "w") as archive:
        archive.writestr("host.json", "{}")

    def run(args, **kwargs):
        command = staging_command(args)
        if command == "id":
            output = (user if args[-1] == "-u" else group).encode()
        elif command == "stat":
            assert "-L" in args
            output = root_owner.encode()
        elif command == "tar":
            with tarfile.open(fileobj=kwargs["stdin"], mode="r") as archive:
                member = archive.getmember("host.json")
                assert (member.uid, member.gid) == expected
            output = b""
        else:
            output = staging_output(args)
        return subprocess.CompletedProcess(args, 0, stdout=output, stderr=b"")

    monkeypatch.setattr(functions_container_controller.subprocess, "run", run)
    controller = staging_controller()
    controller._mount_package_in_container(package)


@pytest.mark.parametrize("existing", ["function_app.py", "lib", "Old", "mounted"])
def test_nonempty_app_root_prevents_staging(monkeypatch, tmp_path, existing):
    package = tmp_path / "app.zip"
    with zipfile.ZipFile(package, "w") as archive:
        archive.writestr("host.json", "{}")
    commands = []

    def run(args, **kwargs):
        commands.append(staging_command(args))
        if commands[-1] == "find":
            assert args[args.index("find") + 1:] == [
                "-H", "/home/site/wwwroot", "-mindepth", "1", "-maxdepth", "1", "-print", "-quit"]
            output = f"/home/site/wwwroot/{existing}\n".encode()
        else:
            output = staging_output(args)
        return subprocess.CompletedProcess(args, 0, stdout=output, stderr=b"")

    monkeypatch.setattr(functions_container_controller.subprocess, "run", run)
    controller = staging_controller()
    with pytest.raises(RuntimeError, match="app root must be empty"):
        controller._mount_package_in_container(package)
    assert commands == ["inspect", "mkdir", "readlink", "find"]


def test_failed_container_start_does_not_remove_existing_container(monkeypatch):
    commands = []

    def run(args, **kwargs):
        commands.append(args)
        return subprocess.CompletedProcess(args, 1, stdout=b"", stderr=b"name already in use")

    monkeypatch.setattr(functions_container_controller.subprocess, "run", run)
    controller = FunctionsContainerController(site_name="existing")
    with pytest.raises(RuntimeError, match="name already in use"):
        controller.spawn_container(image="custom-flex-image")
    assert not controller.safe_kill_container()
    assert [command[1] for command in commands] == ["run"]


def test_override_cleanup_targets_created_container_id(monkeypatch):
    commands = []
    container_id = "a" * 64

    def run(args, **kwargs):
        commands.append(args)
        if args[1] == "run":
            return subprocess.CompletedProcess(args, 0, stdout=container_id.encode(), stderr=b"")
        if args[1] == "port":
            return subprocess.CompletedProcess(args, 1, stdout=b"", stderr=b"port failure")
        return subprocess.CompletedProcess(args, 0, stdout=b"", stderr=b"")

    monkeypatch.setattr(functions_container_controller.subprocess, "run", run)
    monkeypatch.setattr(functions_container_controller.time, "sleep", lambda _: None)
    controller = FunctionsContainerController(
        site_name="unrelated", docker_flags=["--name", "owned", "-p", "0:80", "-d"],
        override_docker_flags=True)
    with pytest.raises(RuntimeError, match="port failure"):
        controller.spawn_container(image="caller-image")
    assert commands[-1] == ["docker", "rm", "-f", container_id]


@pytest.mark.parametrize("kind", ["custom-image", "flags", "external"])
def test_local_staging_rejects_nonstandard_containers(monkeypatch, kind, tmp_path):
    controller = FunctionsContainerController(
        site_name="flex-test",
        container_url="http://localhost:12345" if kind == "external" else None,
        docker_flags=["--mount", "type=bind,src=/tmp,dst=/home/site"] if kind == "flags" else None)

    def run(args, **kwargs):
        output = b"a" * 64 if args[1] == "run" else b"0.0.0.0:12345\n"
        return subprocess.CompletedProcess(args, 0, stdout=output, stderr=b"")

    monkeypatch.setattr(functions_container_controller.subprocess, "run", run)
    monkeypatch.setattr(functions_container_controller.time, "sleep", lambda _: None)
    monkeypatch.delenv("CUSTOM_IMAGE", raising=False)
    monkeypatch.setattr(controller, "_find_latest_mesh_image", lambda *_: "standard-flex-image")
    if kind != "external":
        controller.spawn_container(image="caller-image" if kind == "custom-image" else None)
    with pytest.raises(ValueError, match="standard isolated Flex"):
        controller.assign_container(package_path=tmp_path / "app.zip")


@pytest.mark.parametrize("destination", ["/", "/home", "/home/site", "/home/site/wwwroot"])
def test_mounted_app_root_is_rejected(monkeypatch, tmp_path, destination):
    package = tmp_path / "app.zip"
    with zipfile.ZipFile(package, "w") as archive:
        archive.writestr("host.json", "{}")
    commands = []

    def run(args, **kwargs):
        commands.append(args)
        return subprocess.CompletedProcess(
            args, 0, stdout=f'[{{"Destination":"{destination}"}}]'.encode(), stderr=b"")

    monkeypatch.setattr(functions_container_controller.subprocess, "run", run)
    with pytest.raises(RuntimeError, match="app root must not be mounted"):
        staging_controller()._mount_package_in_container(package)
    assert [command[1] for command in commands] == ["inspect"]


def test_symlinked_app_root_is_rejected(monkeypatch, tmp_path):
    package = tmp_path / "app.zip"
    with zipfile.ZipFile(package, "w") as archive:
        archive.writestr("host.json", "{}")
    commands = []

    def run(args, **kwargs):
        commands.append(staging_command(args))
        output = b"/outside/wwwroot\n" if commands[-1] == "readlink" else staging_output(args)
        return subprocess.CompletedProcess(args, 0, stdout=output, stderr=b"")

    monkeypatch.setattr(functions_container_controller.subprocess, "run", run)
    with pytest.raises(RuntimeError, match="app root must not be a symlink"):
        staging_controller()._mount_package_in_container(package)
    assert commands == ["inspect", "mkdir", "readlink"]


def test_environment_start_failure_cleans_up_azurite(monkeypatch):
    events = []
    environment = FlexConsumptionTestEnvironment(environment_id="cleanup-test")
    monkeypatch.setattr(environment.azurite, "spawn_container", lambda: events.append("start"))
    monkeypatch.setattr(environment.azurite, "safe_kill_container", lambda: events.append("stop"))

    def fail_storage():
        raise RuntimeError("storage unavailable")

    monkeypatch.setattr(environment, "_ensure_blob_container", fail_storage)

    with pytest.raises(RuntimeError, match="storage unavailable"):
        environment.start()
    assert events == ["start", "stop"]
