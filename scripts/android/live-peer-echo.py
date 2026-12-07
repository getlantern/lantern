"""Echo service reachable only from this Android emulator's host loopback."""
import datetime
import socketserver


def note(msg):
    print(datetime.datetime.now(datetime.timezone.utc).isoformat(), msg, flush=True)


class Echo(socketserver.BaseRequestHandler):
    def handle(self):
        note(f"runner echo accepted {self.client_address}")
        self.request.settimeout(180)
        while chunk := self.request.recv(512):
            self.request.sendall(chunk)
            note(f"runner echoed {chunk!r} to {self.client_address}")


with socketserver.ThreadingTCPServer(("127.0.0.1", 19397), Echo) as server:
    note("runner echo listening")
    server.serve_forever()
