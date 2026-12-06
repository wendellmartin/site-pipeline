"""Fake GitHub statuses API for testing pull-deploy.sh.

Appends "<auth header>\t<path>\t<body>" to argv[2] for every POST, and
answers 500 instead of 201 while the file argv[3] exists.
"""
import os
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer

port, record, down_flag = int(sys.argv[1]), sys.argv[2], sys.argv[3]


class Handler(BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0))).decode()
        if os.path.exists(down_flag):
            self.send_response(500)
            self.end_headers()
            return
        with open(record, "a") as f:
            f.write(f"{self.headers.get('Authorization')}\t{self.path}\t{body}\n")
        self.send_response(201)
        self.end_headers()

    def log_message(self, *args):
        pass


HTTPServer(("127.0.0.1", port), Handler).serve_forever()
