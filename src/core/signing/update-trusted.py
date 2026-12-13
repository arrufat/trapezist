#!/usr/bin/env python3
"""Writes trusted.pem: the issuing authorities of qualified certificates that the EU
Trusted Lists grant, for the providers in PROVIDERS, trusted beside the system's roots.
Fetched over HTTPS from the official hosts; the lists' own XML signatures aren't
checked, so review the diff before committing."""
import base64
import pathlib
import textwrap
import urllib.request

from lxml import etree

LOTL = "https://ec.europa.eu/tools/lotl/eu-lotl.xml"
# Territory: providers' names as their list gives them; widen to every provider by
# listing a territory with None
PROVIDERS = {
    # idCAT
    "ES": ["Consorci Administració Oberta de Catalunya - CAOC"],
}
QC_CA = "http://uri.etsi.org/TrstSvc/Svctype/CA/QC"
GRANTED = "http://uri.etsi.org/TrstSvc/TrustedList/Svcstatus/granted"
NS = {"t": "http://uri.etsi.org/02231/v2#", "a": "http://uri.etsi.org/02231/v2/additionaltypes#"}


def fetch(url):
    req = urllib.request.Request(url, headers={"User-Agent": "trusted-list-fetcher"})
    with urllib.request.urlopen(req, timeout=60) as r:
        return etree.fromstring(r.read())


def list_urls(lotl):
    for p in lotl.findall(".//t:PointersToOtherTSL/t:OtherTSLPointer", NS):
        territory = p.findtext(".//t:SchemeTerritory", namespaces=NS)
        mime = p.findtext(".//a:MimeType", namespaces=NS)
        if territory in PROVIDERS and mime == "application/vnd.etsi.tsl+xml":
            yield territory, p.findtext("t:TSLLocation", namespaces=NS)


def authorities(tl, names):
    for tsp in tl.findall(".//t:TrustServiceProvider", NS):
        tsp_name = tsp.findtext("t:TSPInformation/t:TSPName/t:Name", namespaces=NS)
        if names is not None and tsp_name not in names:
            continue
        for info in tsp.findall(".//t:TSPService/t:ServiceInformation", NS):
            if info.findtext("t:ServiceTypeIdentifier", namespaces=NS) != QC_CA:
                continue
            if info.findtext("t:ServiceStatus", namespaces=NS) != GRANTED:
                continue
            service = info.findtext("t:ServiceName/t:Name", namespaces=NS)
            for cert in info.findall("t:ServiceDigitalIdentity//t:X509Certificate", NS):
                yield tsp_name, service, base64.b64decode("".join(cert.text.split()))


def main():
    out = []
    seen = set()
    for territory, url in list_urls(fetch(LOTL)):
        for tsp, service, der in authorities(fetch(url), PROVIDERS[territory]):
            if der in seen:
                continue
            seen.add(der)
            b64 = "\n".join(textwrap.wrap(base64.b64encode(der).decode(), 64))
            out.append(f"# {territory}: {tsp}: {service}\n-----BEGIN CERTIFICATE-----\n{b64}\n-----END CERTIFICATE-----\n")
    if not out:
        raise SystemExit("no authorities found")
    path = pathlib.Path(__file__).with_name("trusted.pem")
    path.write_text("".join(out))
    print(f"{len(out)} authorities written to {path}")


if __name__ == "__main__":
    main()
