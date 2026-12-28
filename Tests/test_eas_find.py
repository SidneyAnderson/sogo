"""Search mails with the ActiveSync Find command, the way Apple Mail does, and open them.

Run against a dedicated SOGo test account. Set SOGO_TEST_URL (ending in /SOGo/),
SOGO_TEST_IMAP_HOST, SOGO_TEST_USER and SOGO_TEST_PASSWORD. HTTP and IMAP use TLS
except for a local fixture on 127.0.0.1. The search in the text of the mails needs
SOGoEASSearchInBody = YES. libwbxml doesn't know the Find code page, so this test
reads and writes WBXML itself.
"""
import base64
from datetime import datetime, timedelta, timezone
from email.message import EmailMessage
from email.utils import format_datetime
import imaplib
import os
import unittest
from urllib import error, parse, request
import uuid

AIRSYNC, EMAIL, FOLDERS, BASE, ITEMS, FIND = 0, 2, 7, 17, 20, 25
FOLDER = "FindTest"


def encode(node):
    out, page = bytearray(b"\x03\x01\x6a\x00"), 0

    def write(item):
        nonlocal page
        code, token, content = item
        if code != page:
            out.extend((0, code))
            page = code
        out.append(token if content is None else token | 0x40)
        if isinstance(content, str):
            out.extend(b"\x03" + content.encode() + b"\x00")
        for child in content if isinstance(content, list) else []:
            write(child)
        if content is not None:
            out.append(1)
    write(node)
    return bytes(out)


def decode(data):
    root = [None, []]
    stack, page, i = [root], 0, 4
    while i < len(data):
        token = data[i]
        i += 1
        if token == 0:
            page = data[i]
            i += 1
        elif token == 1:
            stack.pop()
        elif token == 3:
            end = data.index(0, i)
            stack[-1][1].append(data[i:end].decode())
            i = end + 1
        elif token == 0xC3:
            size = 0
            while True:
                size = size << 7 | data[i] & 0x7F
                i += 1
                if not data[i - 1] & 0x80:
                    break
            stack[-1][1].append(data[i:i + size].decode())
            i += size
        else:
            node = [(page, token & 0x3F), []]
            stack[-1][1].append(node)
            if token & 0x40:
                stack.append(node)
    return root


def nodes(node, *tag):
    for child in node[1]:
        if isinstance(child, list):
            if child[0] == tag:
                yield child
            yield from nodes(child, *tag)


def texts(node, *tag):
    return ["".join(part for part in found[1] if isinstance(part, str)) for found in nodes(node, *tag)]


@unittest.skipUnless(os.environ.get("SOGO_TEST_URL"), "requires a dedicated SOGo test server")
class FindTest(unittest.TestCase):
    def setUp(self):
        self.url = os.environ["SOGO_TEST_URL"].rstrip("/") + "/"
        parts = parse.urlsplit(self.url)
        self.assertTrue(parts.scheme == "https" or (parts.scheme == "http" and parts.hostname == "127.0.0.1"))
        self.user = os.environ["SOGO_TEST_USER"]
        password = os.environ["SOGO_TEST_PASSWORD"]
        self.auth = "Basic " + base64.b64encode(f"{self.user}:{password}".encode()).decode()
        self.device = "FindTest" + uuid.uuid4().hex[:20]
        host = os.environ["SOGO_TEST_IMAP_HOST"]
        self.imap = imaplib.IMAP4(host) if host == "127.0.0.1" else imaplib.IMAP4_SSL(host)
        self.imap.login(self.user, password)
        self.addCleanup(self.imap.logout)
        self.imap.create(FOLDER)

        # The oldest mail is in another folder than the two newer ones
        self.word = "w" + uuid.uuid4().hex[:12]
        now = datetime.now(timezone.utc).replace(microsecond=0)
        self.append(FOLDER, "Größe " + self.word, "apple pear", now - timedelta(days=400))
        self.append("INBOX", "Second", self.word + " apple", now - timedelta(days=200))
        self.append("INBOX", self.word + " third", "plum", now - timedelta(days=100))
        self.addCleanup(self.remove)

        reply = self.eas("FolderSync", (FOLDERS, 0x16, [(FOLDERS, 0x12, "0")]))
        self.folders = {texts(add, FOLDERS, 7)[0]: texts(add, FOLDERS, 8)[0] for add in nodes(reply, FOLDERS, 0x0F)}
        self.inbox = next(texts(add, FOLDERS, 8)[0] for add in nodes(reply, FOLDERS, 0x0F)
                          if texts(add, FOLDERS, 0x0A) == ["2"])

    def append(self, folder, subject, text, date):
        mail = EmailMessage()
        mail["From"] = "Find Test <find@example.org>"
        mail["To"] = self.user
        mail["Subject"] = subject
        mail["Date"] = format_datetime(date)
        mail["Message-ID"] = f"<{uuid.uuid4().hex}@example.org>"
        mail["X-Find-Test"] = self.word
        mail.set_content(text)
        self.assertEqual(self.imap.append(folder, None, imaplib.Time2Internaldate(date), mail.as_bytes())[0], "OK")

    def remove(self):
        for folder in (FOLDER, "INBOX"):
            self.imap.select(folder)
            for uid in self.imap.uid("search", None, "TEXT", self.word)[1][0].split():
                self.imap.uid("store", uid, "+FLAGS.SILENT", r"(\Deleted)")
                self.imap.uid("expunge", uid)

    def post(self, command, data):
        query = parse.urlencode(dict(Cmd=command, User=self.user, DeviceId=self.device, DeviceType="iPhone"))
        req = request.Request(self.url + "Microsoft-Server-ActiveSync?" + query, data=data, headers={
            "Authorization": self.auth, "Content-Type": "application/vnd.ms-sync.wbxml", "MS-ASProtocolVersion": "14.1"})
        try:
            with request.urlopen(req, timeout=60) as response:
                return response.status, response.read()
        except error.HTTPError as exc:
            return exc.code, exc.read()

    def eas(self, command, payload):
        status, reply = self.post(command, encode(payload))
        self.assertEqual(status, 200)
        return decode(reply)

    def find(self, query, folder=None, results="0-100"):
        criterion = [(AIRSYNC, 0x10, "Email")] + ([(AIRSYNC, 0x12, folder)] if folder else [])
        reply = self.eas("Find", (FIND, 5, [
            (FIND, 6, str(uuid.uuid4()).upper()),
            (FIND, 7, [(FIND, 8, [
                (FIND, 9, criterion + [(FIND, 0x0B, query)]),
                (FIND, 0x0C, [(FIND, 0x0D, results), (FIND, 0x0E, None)])])])]))
        self.status = texts(reply, FIND, 0x0A)
        self.range, self.total = texts(reply, FIND, 0x0D), texts(reply, FIND, 0x16)
        return [(texts(hit, EMAIL, 0x14)[0], texts(hit, AIRSYNC, 0x12)[0], texts(hit, AIRSYNC, 0x0D)[0])
                for hit in nodes(reply, FIND, 0x12)]

    def phone(self, typed):
        """The query that Apple Mail makes of what the user has typed."""
        return " OR ".join([f'{field}:"{typed}"' for field in ("to", "cc", "from", "subject")] + [f'"{typed}"'] * 2)

    def test_find_and_open(self):
        hits = self.find(self.phone(self.word))
        self.assertEqual(self.status, ["1", "1"])
        self.assertEqual([hit[0] for hit in hits], [self.word + " third", "Second", "Größe " + self.word])
        self.assertEqual((self.total, self.range), (["3"], ["0-2"]))
        # The ids are the ones of FolderSync and open the mails, also from two folders at once
        self.assertEqual([hit[1] for hit in hits], [self.inbox, self.inbox, self.folders[FOLDER]])
        reply = self.eas("ItemOperations", (ITEMS, 5, [
            (ITEMS, 6, [(ITEMS, 7, "Mailbox"), (AIRSYNC, 0x12, folder), (AIRSYNC, 0x0D, uid),
                        (ITEMS, 8, [(BASE, 5, [(BASE, 6, "1")])])]) for _, folder, uid in hits]))
        self.assertEqual(texts(reply, EMAIL, 0x14), [hit[0] for hit in hits])

    def test_queries(self):
        def subjects(query, **options):
            return [hit[0].split()[0] for hit in self.find(query, **options)]
        # Words match in any order and in any part of the mail
        self.assertEqual(subjects(self.phone("apple " + self.word)), ["Second", "Größe"])
        self.assertEqual(subjects(self.phone(self.word + " größe")), ["Größe"])
        self.assertEqual(subjects(f"{self.word} subject:third"), [self.word])
        self.assertEqual(subjects(f"{self.word} NOT apple"), [self.word])
        self.assertEqual(subjects(self.phone(self.word), folder=self.folders[FOLDER]), ["Größe"])
        # Pages
        self.assertEqual(subjects(self.phone(self.word), results="1-1"), ["Second"])
        self.assertEqual((self.total, self.range), (["3"], ["1-1"]))
        self.assertEqual(subjects(self.phone(self.word + "x")), [])
        self.assertEqual((self.status, self.total, self.range), (["1", "1"], ["0"], []))

    def test_hostile_requests(self):
        for query in (f'"{self.word}\\" UNSEEN "', f"{self.word}\r\nx LOGOUT\r\n", "(" * 5000, 'subject:"', "OR AND NOT"):
            self.find(query)
        good = encode((FIND, 5, [(FIND, 7, [(FIND, 8, [(FIND, 9, [(FIND, 0x0B, self.word)])])])]))
        for size in range(len(good)):
            self.assertLess(self.post("Find", good[:size])[0], 502)
        self.assertEqual(len(self.find(self.phone(self.word))), 3)


if __name__ == "__main__":
    unittest.main()
