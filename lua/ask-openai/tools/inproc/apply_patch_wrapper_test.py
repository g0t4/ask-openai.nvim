import sys
from io import StringIO
from unittest.mock import Mock
from subprocess import CalledProcessError

import pytest
import apply_patch_wrapper

def test_de_dupe_in_middle_between_multiple_patches(monkeypatch, capsys):
    # key parts:
    # 1. two Ends in the middle (with a Begin after)...
    #    ensure replace two Ends with one End doesn't mess up splitting out second Patch block
    # 2. ends with multiple End Patch lines... make sure they collapse into one
    #    last one has no \n at end of line, curveball too
    # 3. two Patch blocks, must be split apart and echo'd back what they will do
    #
    # FYI careful, don't try to patch this file ;)
    content = ("""*** Begin Patch
*** Add File: foo.py
+ foo
*** End Patch
*** End Patch
*** Begin Patch
*** Add File: bar.py
+ bar
*** End Patch
*** End Patch
*** End Patch""")

    monkeypatch.setattr(sys, "stdin", StringIO(content))
    monkeypatch.setattr(sys, "argv", ["apply_patch_wrapper.py", "--dry-run"])
    run = Mock()
    monkeypatch.setattr(apply_patch_wrapper.subprocess, "run", run)
    apply_patch_wrapper.main()
    run.assert_not_called()

    out = capsys.readouterr().out
    assert "Found 2 patch blocks" in out
    assert """*** Begin Patch
*** Add File: foo.py
+ foo
*** End Patch
*** Begin Patch
*** Add File: bar.py
+ bar
*** End Patch


Found 2 patch blocks, running one at a time...
## Applying patch #1:
*** Begin Patch
*** Add File: foo.py
+ foo
*** End Patch


## Applying patch #2:
*** Begin Patch
*** Add File: bar.py
+ bar
*** End Patch

""" in out

    # print(out)


@pytest.mark.parametrize("operation", ["Add", "Update", "Delete"])
def test_restores_missing_begin_before_file_operation(monkeypatch, operation):
    patch = f"*** {operation} File: path with spaces\n*** End Patch\n"
    monkeypatch.setattr(sys, "stdin", StringIO(patch))
    monkeypatch.setattr(sys, "argv", ["apply_patch_wrapper.py"])
    run = Mock()
    monkeypatch.setattr(apply_patch_wrapper.subprocess, "run", run)
    apply_patch_wrapper.main()
    assert run.call_count == 1
    assert run.call_args.kwargs["input"] == "*** Begin Patch\n" + patch


@pytest.mark.parametrize("patch", [
    "*** Begin Patch\n*** Delete File: foo\n*** End Patch",
    "*** Begin Patch\n*** Update File: foo\n@@\n-old\n+new",
    "*** Update File: \n*** End Patch",
    "comment\n*** Update File: foo\n*** End Patch",
    "+*** Update File: foo\n*** End Patch",
])
def test_preserves_inputs_outside_missing_begin_case(monkeypatch, patch):
    monkeypatch.setattr(sys, "stdin", StringIO(patch))
    monkeypatch.setattr(sys, "argv", ["apply_patch_wrapper.py"])
    run = Mock()
    monkeypatch.setattr(apply_patch_wrapper.subprocess, "run", run)
    apply_patch_wrapper.main()
    assert run.call_count == 1
    assert run.call_args.kwargs["input"] == patch


def test_multi_patch_stops_on_first_rejected_block(monkeypatch):
    first = "*** Add File: a\n+a\n*** End Patch\n"
    second = "*** Begin Patch\n*** Delete File: b\n*** End Patch\n"
    monkeypatch.setattr(sys, "stdin", StringIO(first + second + second))
    monkeypatch.setattr(sys, "argv", ["apply_patch_wrapper.py"])
    run = Mock(side_effect=[None, CalledProcessError(1, "apply_patch")])
    monkeypatch.setattr(apply_patch_wrapper.subprocess, "run", run)

    with pytest.raises(CalledProcessError):
        apply_patch_wrapper.main()

    assert [call.kwargs["input"] for call in run.call_args_list] == [
        "*** Begin Patch\n" + first, second,
    ]
    assert all(call.kwargs["check"] for call in run.call_args_list)

@pytest.mark.parametrize("ending", ["", "\n"])
def test_wraps_bare_multi_file_body_without_changing_hunks(monkeypatch, ending):
    body = "*** Add File: a\n+*** End Patch\n+\n*** Update File: b\n@@\n-old\n+new"
    monkeypatch.setattr(sys, "stdin", StringIO(body + ending))
    monkeypatch.setattr(sys, "argv", ["apply_patch_wrapper.py"])
    run = Mock()
    monkeypatch.setattr(apply_patch_wrapper.subprocess, "run", run)
    apply_patch_wrapper.main()
    assert run.call_args.kwargs["input"] == "*** Begin Patch\n" + body + "\n*** End Patch\n"


@pytest.mark.parametrize(("begin", "footer"), [
    ("*** Begin Patch\n", "*** End of Patch"),
    ("", "*** End of patch"),
    ("", "*** End of Patch"),
])
def test_normalizes_end_of_patch_marker(monkeypatch, begin, footer):
    body = f"*** Add File: example\n+{footer}\n"
    monkeypatch.setattr(sys, "stdin", StringIO(begin + body + footer))
    monkeypatch.setattr(sys, "argv", ["apply_patch_wrapper.py"])
    run = Mock()
    monkeypatch.setattr(apply_patch_wrapper.subprocess, "run", run)
    apply_patch_wrapper.main()
    assert run.call_args.kwargs["input"] == "*** Begin Patch\n" + body + "*** End Patch"


@pytest.mark.integration
@pytest.mark.parametrize(("suffix", "succeeds"), [
    ("*** End of File", True),
    ("*** End Patch\ntrailing text", False),
])
def test_bare_update_boundaries_with_real_parser(tmp_path, monkeypatch, suffix, succeeds):
    monkeypatch.chdir(tmp_path)
    target = tmp_path / "example"
    target.write_text("old\nmiddle\nold\n")
    patch = "*** Update File: example\n@@\n-old\n+new\n" + suffix
    monkeypatch.setattr(sys, "stdin", StringIO(patch))
    monkeypatch.setattr(sys, "argv", ["apply_patch_wrapper.py"])

    if succeeds:
        apply_patch_wrapper.main()
        assert target.read_text() == "old\nmiddle\nnew\n"
    else:
        with pytest.raises(CalledProcessError):
            apply_patch_wrapper.main()
        assert target.read_text() == "old\nmiddle\nold\n"
