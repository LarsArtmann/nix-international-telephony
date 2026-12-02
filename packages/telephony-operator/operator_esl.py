"""Minimal FreeSWITCH event socket client (inbound mode) for the operator
API. Raised messages carry short fixed texts: no OS error detail and never
the password."""

import socket


class EslError(RuntimeError):
    """Event socket failure: connection, authentication or protocol trouble,
    or the command's own refusal (FreeSWITCH's -ERR text is `reply` then)."""

    def __init__(self, message, reply=""):
        super().__init__(message)
        self.reply = reply


class EslClient:
    """Minimal FreeSWITCH event socket client, inbound mode.

    One short-lived TCP connection per api() call, mirroring the cost of
    the fs_cli process-per-call it replaces. The password travels inside
    the established session, never on a command line. Raised messages
    carry short fixed texts: no OS error detail and never the password.
    """

    def __init__(self, host, port, password, timeout):
        self.host = host
        self.port = port
        self.password = password
        self.timeout = timeout

    def _read_headers(self, sock):
        """Read one header block (terminated by a blank line). FreeSWITCH
        ends lines with \n; \r\n is tolerated. Byte-by-byte is fine: the
        block is tiny and bounded by the socket timeout."""
        data = bytearray()
        while not data.endswith(b"\n\n") and not data.endswith(b"\r\n\r\n"):
            chunk = sock.recv(1)
            if not chunk:
                raise EslError("event socket closed the connection early")
            data += chunk
            if len(data) > 65536:
                raise EslError("event socket header too large")
        headers = {}
        for raw_line in data.decode("utf-8", errors="replace").split("\n"):
            line = raw_line.strip("\r")
            if not line:
                continue
            name, _, value = line.partition(":")
            headers[name.strip()] = value.strip()
        return headers

    def api(self, command):
        try:
            with socket.create_connection((self.host, self.port), timeout=self.timeout) as sock:
                headers = self._read_headers(sock)
                if headers.get("Content-Type") != "auth/request":
                    raise EslError("event socket did not request authentication")
                sock.sendall(f"auth {self.password}\n\n".encode())
                headers = self._read_headers(sock)
                reply = headers.get("Reply-Text", "")
                if not reply.startswith("+OK"):
                    raise EslError(f"event socket refused authentication: {reply}")
                sock.sendall(f"api {command}\n\n".encode())
                headers = self._read_headers(sock)
                if headers.get("Content-Type") != "api/response":
                    raise EslError("event socket sent no api response")
                length_text = headers.get("Content-Length")
                if length_text is None or not length_text.isdigit():
                    raise EslError("event socket reply has no valid content length")
                length = int(length_text)
                body = bytearray()
                while len(body) < length:
                    chunk = sock.recv(min(65536, length - len(body)))
                    if not chunk:
                        raise EslError("event socket closed the connection early")
                    body += chunk
        except EslError:
            raise
        except TimeoutError as exc:
            # socket.timeout is an alias of TimeoutError on py3.10+
            raise EslError("event socket timed out") from exc
        except OSError as exc:
            raise EslError("event socket connection failed") from exc
        text = body.decode("utf-8", errors="replace")
        refusal = text.strip()[:200]
        if refusal.startswith(("-ERR", "-ERROR", "-USAGE")):
            raise EslError(f"event socket refused the command: {refusal}", reply=refusal)
        return text
