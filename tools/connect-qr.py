# Shows the QR that connects the iPhone app to Nora: noraglasses://connect?server=...&token=...
# Scan it with the iPhone camera. The token stays on this PC (state/relay.token) and in the phone's Keychain.
#   python tools/connect-qr.py   -> writes state/connect-qr.png (gitignored)
import pathlib, urllib.parse, qrcode
root = pathlib.Path(__file__).resolve().parent.parent
token = (root / "state" / "relay.token").read_text().strip()
url = "noraglasses://connect?" + urllib.parse.urlencode({"server": "https://agentic.norrita.com/api/v1", "token": token})
qrcode.make(url, box_size=10, border=3).save(root / "state" / "connect-qr.png")
print(root / "state" / "connect-qr.png")
