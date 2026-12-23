"""A mail server without encryption or login that keeps the messages in /tmp/mail.txt."""
import socketserver
import threading

LOCK = threading.Lock()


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
                # In one go: jobs that end together send their emails at the same time.
                text = "".join(line + "\n" for line in iter(self.read, "."))
                with LOCK, open("/tmp/mail.txt", "a") as mail:
                    mail.write(text)
                self.say("250 ok")
            elif command == "QUIT" or not command:
                self.say("221 bye")
                return
            else:
                self.say("250 ok")


socketserver.ThreadingTCPServer(("127.0.0.1", 25), Handler).serve_forever()
