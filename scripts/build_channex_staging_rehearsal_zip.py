"""VAY-2712: builds infra/channex_staging_rehearsal/handler.zip from handler.py, byte for byte the same every time
(fixed date and file mode), so the Lambda's code hash changes only when the code does. Run after editing
handler.py and commit both: python3 scripts/build_channex_staging_rehearsal_zip.py
scripts/test_channex_staging_rehearsal.py fails when the committed zip doesn't match handler.py."""

import io
import pathlib
import zipfile

FOLDER = pathlib.Path(__file__).resolve().parent.parent / "infra" / "channex_staging_rehearsal"


def build():
    entry = zipfile.ZipInfo("handler.py", date_time=(2026, 1, 1, 0, 0, 0))
    entry.external_attr = 0o100644 << 16
    entry.compress_type = zipfile.ZIP_STORED  # no zlib: the same bytes on every machine
    out = io.BytesIO()
    with zipfile.ZipFile(out, "w") as archive:
        archive.writestr(entry, (FOLDER / "handler.py").read_bytes())
    return out.getvalue()


if __name__ == "__main__":
    (FOLDER / "handler.zip").write_bytes(build())
    print("wrote", FOLDER / "handler.zip")
