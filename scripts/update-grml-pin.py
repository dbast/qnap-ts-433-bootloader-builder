import re
from pathlib import Path
from urllib.request import urlopen


def main() -> None:
    installer = Path(__file__).with_name("populate-recover.sh")
    source = installer.read_text(encoding="utf-8")
    versions = re.findall(
        r"^grml_version='([0-9]{4}\.[0-9]{2})'$", source, re.MULTILINE
    )
    if len(versions) != 1:
        raise SystemExit(f"Expected one Grml version pin in {installer.name}.")
    version = versions[0]
    iso = f"grml-small-{version}-arm64.iso"
    url = f"https://ftp-master.grml.org/SHA256SUMS-{version}"

    try:
        with urlopen(url, timeout=30) as response:
            if not response.url.startswith("https://"):
                raise SystemExit("Grml checksum list redirected away from HTTPS.")
            manifest = response.read().decode("ascii")
    except (OSError, UnicodeError) as error:
        raise SystemExit(f"Could not fetch Grml checksums: {error}") from None

    hashes = re.findall(
        rf"^([0-9a-f]{{64}}) [ *]{re.escape(iso)}$", manifest, re.MULTILINE
    )
    if len(hashes) != 1:
        raise SystemExit(f"Expected one SHA-256 for {iso} in {url}.")

    updated, count = re.subn(
        r"^grml_sha256='[^'\n]*'$",
        f"grml_sha256='{hashes[0]}'",
        source,
        flags=re.MULTILINE,
    )
    if count != 1:
        raise SystemExit(f"Expected one Grml SHA-256 pin in {installer.name}.")
    if updated != source:
        installer.write_text(updated, encoding="utf-8")
        print(f"Updated SHA-256 for {iso} in {installer.name}.")


if __name__ == "__main__":
    main()
