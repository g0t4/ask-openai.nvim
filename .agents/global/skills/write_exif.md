---
description: Write text such as an image-generation prompt into EXIF metadata and verify the stored values with ExifTool.
---

For a prompt in a WebP image, the example below writes ImageDescription and UserComment. Adapt the tags to the request. ExifTool keeps the original beside the edited image as `image.webp_original` on the first edit.

In Xonsh Python mode, capture the intended text once. For a macOS clipboard request, use `prompt = subprocess.check_output(["pbpaste"]).decode("utf-8")` after importing subprocess. Pass each assignment as one argument so quotes, newlines, and dollar signs stay literal.

```python
import json
import subprocess

if not prompt:
    raise ValueError("Expected nonempty prompt text")

image = "image.webp"
tags = ["IFD0:ImageDescription", "ExifIFD:UserComment"]
subprocess.run(["exiftool", *(f"-{tag}={prompt}" for tag in tags), image], check=True)

stored, = json.loads(subprocess.check_output(
    ["exiftool", "-j", "-G1", "-n", *(f"-{tag}" for tag in tags), image]
))
for tag in tags:
    if stored.get(tag) != prompt:
        raise ValueError(f"EXIF read-back mismatch for {tag}")
```

An empty assignment deletes a tag in ExifTool. If a clipboard read returns empty, stop before writing. Report which tags matched and where the backup is. The prompt itself can stay out of the tool output.
