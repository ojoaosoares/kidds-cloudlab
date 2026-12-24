#!/usr/bin/env python3
"""Minimal aioquic HTTP/3 server for Slow-QUIC dataset collection."""
import argparse
import asyncio
from aioquic.asyncio.protocol import QuicConnectionProtocol
from aioquic.asyncio.server import serve
from aioquic.h3.connection import H3_ALPN, H3Connection
from aioquic.h3.events import DataReceived, HeadersReceived
from aioquic.quic.configuration import QuicConfiguration

LARGE_BODY = b"x" * (1024 * 1024)


class H3ServerProto(QuicConnectionProtocol):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)
        self.h3 = H3Connection(self._quic)

    def quic_event_received(self, event):
        for h3_ev in self.h3.handle_event(event):
            if isinstance(h3_ev, HeadersReceived):
                headers = dict(h3_ev.headers)
                path = headers.get(b":path", b"/")
                body = LARGE_BODY if path.startswith(b"/large.bin") else b"ok\n"
                if h3_ev.stream_ended:
                    self.h3.send_headers(
                        stream_id=h3_ev.stream_id,
                        headers=[(b":status", b"200"), (b"content-length", str(len(body)).encode())],
                    )
                    self.h3.send_data(stream_id=h3_ev.stream_id, data=body, end_stream=True)
            elif isinstance(h3_ev, DataReceived) and h3_ev.stream_ended:
                self.h3.send_headers(
                    stream_id=h3_ev.stream_id,
                    headers=[(b":status", b"200"), (b"content-length", b"3")],
                )
                self.h3.send_data(stream_id=h3_ev.stream_id, data=b"ok\n", end_stream=True)


async def main_async(host, port, cert, key):
    cfg = QuicConfiguration(is_client=False, alpn_protocols=H3_ALPN)
    cfg.load_cert_chain(cert, key)
    await serve(host, port, configuration=cfg, create_protocol=H3ServerProto)
    await asyncio.Future()


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--host", default="0.0.0.0")
    p.add_argument("--port", type=int, default=4433)
    p.add_argument("--cert", default="/etc/nginx/ssl/self.crt")
    p.add_argument("--key", default="/etc/nginx/ssl/self.key")
    args = p.parse_args()
    asyncio.run(main_async(args.host, args.port, args.cert, args.key))


if __name__ == "__main__":
    main()
