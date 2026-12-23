"""A mail server without encryption or login that keeps the messages in /tmp/mail.txt."""
import socketserver


class Handler(socketserver.StreamRequestHandler):
    def say(self, text):
        self.wfile.write(text.encode() + b"\r\n")

    def read(self):
        return self.rfile.readline().decode().rstrip("\r\n")

    def handle(self):
        self.say("220 test")
        while True:
            command = self.read().upper()
            if command == "DATA":
                self.say("354 go ahead")
                with open("/tmp/mail.txt", "a") as mail:
                    for line in iter(self.read, "."):
                        mail.write(line + "\n")
                self.say("250 ok")
            elif command == "QUIT" or not command:
                self.say("221 bye")
                return
            else:
                self.say("250 ok")


socketserver.ThreadingTCPServer(("127.0.0.1", 25), Handler).serve_forever()
