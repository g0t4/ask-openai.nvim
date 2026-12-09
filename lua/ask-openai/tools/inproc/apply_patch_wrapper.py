# this is a stopgap solution for when gptoss generates multiple patches in one patch file
# - no idea why this isn't supported OOB
#   alternatives all entail more instructions to every call to the model:
#   - tell it not to, pray it never does
#   fail if it does and explain in output
#   - then model has to generate again and hopefully that works

# This happens when:
# *** Begin Patch
# ...
# *** End Patch
# *** Begin Patch
# ...
# *** End Patch

import argparse
import re
import subprocess
import sys
from pathlib import Path

# cat lua/ask-openai/tools/inproc/test-multi-patch.patch | python3 lua/ask-openai/tools/inproc/apply_patch_splitter.py

def main() -> None:
    """ This wrapper extends apply_patch command
    - apply multiple patches (not natively supported in apply_patch, but is trivial to handle)
    - add dry-run mode
    - fix issues without modifying upstream tool (i.e. de-duplicate End Patch)
    """

    # # use sleep if need to test slow apply_patch tool call... better yet add some automated testing
    # # better yet, test immediate kill which should beat this to the punch (test it in nvim btw e2e test around agent tools most likely if I need confidence in it)
    # import time
    # time.sleep(3)

    parser = argparse.ArgumentParser()
    parser.add_argument(
        "--dry-run",
        action="store_true",
        help="Print the patch content without applying it",
    )
    args = parser.parse_args()

    content = sys.stdin.read()

    content = re.sub(r"^\*\*\* End of [Pp]atch$", "*** End Patch", content, flags=re.MULTILINE)

    # de-duplicate consecutive "*** End Patch" lines (collapse into one)
    #  often happens w/ gptoss at the end of a patch file
    #  really no reason not to just ignore this
    #    maybe a sign that the model "forgot" something...
    #    more likely just a mistake in "closing" out the patch
    #    I've noticed this with mutli Patch examples
    content = re.sub(r"(^\*\*\* End Patch$\n*){2,}", "*** End Patch\n", content, flags=re.MULTILINE)  # https://regexr.com/8j95j

    # Qwen sometimes starts directly with the first file operation.
    # Failed call and successful retry: https://github.com/g0t4/datasets/blob/6e102a6f7460b85495fbd3856bd8db619e288039/ask_traces/agents/2026-12/2026-12-08_003/1796787921-trace.jsonl#L124-L127
    first_line = content.partition("\n")[0]
    if re.fullmatch(r"\*\*\* (?:Add|Update|Delete) File: \S.*", first_line):
        if content.rstrip("\n").endswith("\n*** End Patch"):
            content = "*** Begin Patch\n" + content
        elif not re.search(r"^\*\*\* (?:Begin|End) Patch$", content, re.MULTILINE):
            separator = "" if content.endswith("\n") else "\n"
            content = "*** Begin Patch\n" + content + separator + "*** End Patch\n"

    if args.dry_run:
        import rich
        rich.print("[blue]de-dupe End Patch:[/]")
        print(content)
        print()

    # * codex rust based apply_patch
    apply_patch_rs = Path("~/repos/github/openai/codex/codex-rs/target/release/apply_patch").expanduser()  # https://regexr.com/8j95m
    count_begins = len(re.findall(r"^\*\*\* Begin Patch$", content, flags=re.MULTILINE))
    if count_begins <= 1:
        if not args.dry_run:
            subprocess.run([apply_patch_rs], input=content, text=True, check=True)
        return

    # Split the content on each "*** Begin Patch"
    raw_patches = re.split(r"(^\*\*\* Begin Patch$)", content, flags=re.MULTILINE)
    # Recombine split parts so each starts with Begin Patch
    patches = []
    for i in range(1, len(raw_patches), 2):
        marker = raw_patches[i]
        body = raw_patches[i + 1] if i + 1 < len(raw_patches) else ""
        patches.append(f"{marker}{body}")

    print(f"Found {count_begins} patch blocks, running one at a time...")

    for i, patch in enumerate(patches, start=1):
        print(f"## Applying patch #{i}:")
        for line in patch.split("\n"):
            print(f"{line}")
        print()
        if not args.dry_run:
            subprocess.run([apply_patch_rs], input=patch, text=True, check=True)

if __name__ == "__main__":
    main()
