"""Echo service reachable only from this Android emulator's host loopback."""
import socketserver


class Echo(socketserver.BaseRequestHandler):
    def handle(self):
        self.request.settimeout(180)
        while chunk := self.request.recv(512):
            self.request.sendall(chunk)


with socketserver.ThreadingTCPServer(("127.0.0.1", 19397), Echo) as server:
    server.serve_forever()
