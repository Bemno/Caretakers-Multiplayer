"""TLS for GitHub and the bug report webhook.

A player's coopnet failed both with CERTIFICATE_VERIFY_FAILED (0.2.19 log): that
Windows lacked the root certificate. Mozilla's roots from certifi are added to the
system's, so either list is enough.
"""
import ssl

_context = None


def context():
    global _context
    if _context is None:
        ctx = ssl.create_default_context()
        try:
            import certifi
            ctx.load_verify_locations(certifi.where())
        except (ImportError, OSError, ssl.SSLError):
            pass
        _context = ctx
    return _context
