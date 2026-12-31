"""What becomes of a message sent from the web chat: its card must give way to the real message, or
leave once it is clear there will not be one — never sit at the bottom of the conversation for good.

Drives the whole production page against a stubbed Mac, with the page's clock under control.
Run with python3 Tests/FleetViewChatTests/sent.py [page.swift] (Playwright and Chrome required).
"""
from pathlib import Path
from urllib.parse import urlparse, parse_qs
import datetime, hashlib, json, sys
from playwright.sync_api import sync_playwright

default = Path(__file__).resolve().parents[2] / 'Sources/FleetView/Remote/WebDashboardPage.swift'
source = Path(sys.argv[1] if len(sys.argv) > 1 else default).read_text()
html = source.split('static let html = #"""\n', 1)[1].rsplit('"""#', 1)[0]
CARD = '00000000-0000-4000-8000-000000000001'
ORIGIN = 'http://fleetview.test'


class Mac:
    """The stub: a card with a status, a transcript and a screen; `on_type` is what a send does."""
    def __init__(self):
        self.status, self.session, self.shell = 'idle', 'A', False
        self.msgs, self.options, self.typed, self.submit = [], [], [], 'submitted'
        self.sides, self.queued = [], []
        self.at, self.on_type, self.now = 0, lambda text: None, None

    def say(self, role, text, ago=0, at=None, **more):
        self.at += 100
        ts = datetime.datetime.fromtimestamp(self.now() / 1000 - ago, datetime.timezone.utc)
        m = dict(role=role, kind='text', text=text, at=self.at if at is None else at, sub=False,
                 pending=False, queued=False, ts=ts.isoformat().replace('+00:00', 'Z'))
        m.update(more)
        self.msgs.append(m)
        return m

    def handle(self, route):
        url = urlparse(route.request.url)
        q = {k: v[0] for k, v in parse_qs(url.query).items()}
        def answer(obj, tagged=False):
            body = json.dumps(obj, sort_keys=True)
            tag = '"' + hashlib.sha1(body.encode()).hexdigest() + '"'
            if tagged and route.request.headers.get('if-none-match') == tag:
                return route.fulfill(status=304, headers={'ETag': tag})
            route.fulfill(status=200, body=body, content_type='application/json',
                          headers={'ETag': tag} if tagged else {})
        if url.path == '/':
            return route.fulfill(status=200, body=html, content_type='text/html; charset=utf-8')
        if url.path == '/state':
            return answer(dict(projects=[], clusters=[], terminals=[
                dict(id=CARD, name='card', status=self.status, agent='claude', project='', cwd='/')]))
        if url.path == '/conversation':
            info = dict(status=self.status, shell=self.shell, options=self.options, contextTokens=0,
                        contextWindow=0, shared=1, branches=0, more=False)
            if not self.shell:
                info['session'] = self.session
            if self.sides:
                info['sides'] = self.sides
                info['session'] = q.get('side', self.session)
                if any(s['open'] and q.get('side', s['id']) == s['id'] for s in self.sides):
                    info['queueThread'] = info['session']
            return answer(dict(messages=[] if self.shell else self.msgs, info=info), tagged=True)
        if url.path == '/conversation/send':
            self.queued.append((route.request.method, q.get('id'), q.get('side'),
                                route.request.headers.get('x-fleetview-thread'), route.request.post_data))
            return answer(dict(submit='queued'))
        if url.path == '/capture':
            return route.fulfill(status=200, body='% ' + '\n% '.join(self.typed), content_type='text/plain')
        if url.path == '/type':
            self.typed.append(q['text'])
            self.on_type(q['text'])
            return answer(dict(ok=True, submit=self.submit))
        if url.path in ('/panel-meta', '/ping'):
            return answer(dict(exists=False))
        route.fulfill(status=404, body='')


results = []


def scenario(name):
    def run(fn):
        mac = Mac()
        page = browser.new_page()
        errors = []
        page.on('pageerror', lambda e: errors.append(str(e)))
        page.route('**/*', mac.handle)
        page.clock.install()
        page.goto(ORIGIN + '/')
        mac.now = lambda: page.evaluate('Date.now()')
        def wait(seconds):                       # in steps: each poll needs a real round trip
            for _ in range(int(seconds * 2)):
                page.clock.run_for(500)
                page.evaluate('new Promise(r=>r())')
                page.wait_for_timeout(8)
        page.open_card = lambda: (page.evaluate(f'openTerm("{CARD}","card")'), wait(2))
        def send(text):
            page.evaluate('t=>{document.getElementById("inputtext").value=t; sendText();}', text)
        waiting = lambda: page.evaluate('[...document.querySelectorAll("#chat .msg.sending .mtext")].map(n=>n.textContent.trim())')
        ok = why = None
        try:
            fn(mac, page, send, wait, waiting)
            ok = True
        except AssertionError as e:
            ok, why = False, str(e)
        if errors:
            ok, why = False, (why or '') + ' page errors: ' + '; '.join(errors)
        results.append(ok)
        print(('PASS: ' if ok else 'FAIL: ') + name + ('' if ok else ' — ' + str(why)))
        page.close()
    return run


def gone(waiting, what='still at the bottom'):
    assert waiting() == [], f'{what}: {[w[:40] for w in waiting()]}'


with sync_playwright() as playwright:
    browser = playwright.chromium.launch(channel='chrome', headless=True)

    @scenario('a message that reaches the conversation gives way to it, marked received')
    def _(mac, page, send, wait, waiting):
        mac.say('user', 'hello'); mac.say('assistant', 'hi')
        page.open_card()
        send('继续')
        assert waiting() == ['继续'], 'not shown at once'
        mac.status = 'working'; mac.say('user', '继续')
        wait(3)
        gone(waiting)
        assert page.locator('#chat .sst.ok').count() == 1, 'not marked received'

    @scenario('the command that starts an agent in a shell does not stay under its conversation')
    def _(mac, page, send, wait, waiting):
        mac.shell, mac.status, mac.session = True, 'shell', None
        page.open_card()
        def start(text):
            mac.shell, mac.status, mac.session = False, 'idle', 'new'
            mac.say('user', 'claude'); mac.say('assistant', '我在')
        mac.on_type = start; mac.submit = 'sent'
        send('claude --dangerously-skip-permissions claude --dangerously-skip-permissions')
        wait(6)
        gone(waiting)
        assert page.locator('#chat .msg').count() == 2, 'conversation not shown'

    @scenario('a message written after an interrupted one, merged into it by the Mac, is recognised')
    def _(mac, page, send, wait, waiting):
        mac.say('assistant', 'working on it')
        m = mac.say('user', '[Request interrupted by user]', ago=600)
        page.open_card()
        def merge(text): m['text'] += '\n' + text; mac.status = 'working'
        mac.on_type = merge
        send('先别改接口\n只改测试')
        wait(4)
        gone(waiting)

    @scenario('two messages sent together and recorded as one are both recognised')
    def _(mac, page, send, wait, waiting):
        mac.say('user', 'go'); mac.say('assistant', 'ok'); mac.status = 'working'
        page.open_card()
        send('第一条'); send('第二条')
        wait(1)
        assert waiting() == ['第一条', '第二条'], f'while queued: {waiting()}'
        mac.say('user', '第一条\n第二条', queued=True)
        wait(3)
        gone(waiting)

    @scenario('/model leaves, and the card does not claim to be running')
    def _(mac, page, send, wait, waiting):
        mac.say('user', 'go'); mac.say('assistant', 'ok')
        page.open_card()
        send('/model')
        wait(6)
        gone(waiting)
        assert page.locator('#chat .runbar').count() == 0, 'shown as running'

    @scenario('a digit that answers a menu leaves while the agent works on')
    def _(mac, page, send, wait, waiting):
        mac.say('user', 'go'); mac.status = 'needsYou'
        mac.options = [dict(n='1', label='Yes'), dict(n='2', label='No')]
        page.open_card()
        def answer(text): mac.status, mac.options = 'working', []
        mac.on_type = answer
        send('1')
        wait(6)
        gone(waiting)

    @scenario('the first message after /clear is recognised in the new, shorter session')
    def _(mac, page, send, wait, waiting):
        for i in range(20): mac.say('user', f'q{i}'); mac.say('assistant', f'a{i}')
        page.open_card()
        def fresh(text):
            mac.session, mac.msgs, mac.at, mac.status = 'B', [], 0, 'working'
            mac.say('user', text)
        mac.on_type = fresh
        send('新的开始')
        wait(3)
        gone(waiting)

    @scenario('anything else the agent never records leaves once it is at rest')
    def _(mac, page, send, wait, waiting):
        mac.say('user', 'go'); mac.say('assistant', 'ok')
        page.open_card()
        send('! ls')
        wait(5)
        assert waiting() == ['! ls'], 'left too early'
        wait(12)
        gone(waiting)
        assert page.locator('#chat .runbar').count() == 0, 'shown as running'

    @scenario('a message queued behind a long turn stays until the agent takes it')
    def _(mac, page, send, wait, waiting):
        mac.say('user', 'go'); mac.say('assistant', 'on it'); mac.status = 'working'
        page.open_card()
        send('然后再跑一遍测试')
        wait(60)
        assert waiting() == ['然后再跑一遍测试'], 'dropped while still queued'
        mac.say('user', '然后再跑一遍测试', queued=True)
        wait(3)
        gone(waiting)

    @scenario('saying the same thing again is not answered by the first time')
    def _(mac, page, send, wait, waiting):
        mac.say('user', '继续'); mac.say('assistant', 'ok'); mac.status = 'working'
        page.open_card()
        send('继续'); send('继续')
        wait(3)
        assert waiting() == ['继续', '继续'], f'{waiting()}'
        mac.say('user', '继续')
        mac.say('assistant', 'once')
        wait(3)
        assert waiting() == ['继续'], f'after one arrived: {waiting()}'
        mac.say('user', '继续')
        wait(3)
        gone(waiting)

    @scenario('a word inside another message is not taken for it')
    def _(mac, page, send, wait, waiting):
        mac.say('user', 'go'); mac.say('assistant', 'ok'); mac.status = 'working'
        page.open_card()
        send('继续')
        mac.say('user', '请继续做另一件事')
        wait(4)
        assert waiting() == ['继续'], f'{waiting()}'

    @scenario('one typed but not submitted stays, with its button')
    def _(mac, page, send, wait, waiting):
        mac.say('user', 'go'); mac.say('assistant', 'ok'); mac.submit = 'stuck'
        page.open_card()
        send('没提交上去的话')
        wait(40)
        assert waiting() == ['没提交上去的话'], 'dropped'
        assert page.locator('#chat [data-sact=enter]').count() == 1, 'no button'

    @scenario('the first message to an agent with an empty conversation stays in view until recorded')
    def _(mac, page, send, wait, waiting):
        mac.session = 'fresh'
        page.open_card()
        send('你好')
        wait(3)
        assert waiting() == ['你好'], f'{waiting()}'
        mac.say('user', '你好'); mac.status = 'working'
        wait(3)
        gone(waiting)

    @scenario('a prompt past the length the Mac cuts at is recognised by its beginning')
    def _(mac, page, send, wait, waiting):
        mac.say('user', 'go'); mac.say('assistant', 'ok')
        page.open_card()
        long = '长' * 6500
        mac.status = 'working'
        send(long)
        mac.say('user', long[:6000] + '…')
        wait(3)
        gone(waiting)

    @scenario('an open Codex side chat owns its draft, delivery and receipt separately from its parent')
    def _(mac, page, send, wait, waiting):
        side = '00000000-0000-4000-8000-000000000002'
        mac.sides = [dict(id=side, title='test', started='2027-01-01T00:00:00Z', open=True)]
        mac.say('user', 'hello')
        page.open_card()
        page.locator('#inputtext').fill('main draft')
        page.evaluate('id=>pickSide(id)', side)
        wait(2)
        assert page.locator('#inputtext').is_visible() and not page.locator('#inputtext').input_value()
        send('旁聊继续')
        wait(12)
        assert waiting() == ['旁聊继续'], 'queued text can wait longer than the terminal grace period'
        page.locator('#inputtext').fill('side draft')
        page.evaluate('pickSide("")')
        wait(2)
        gone(waiting)
        assert page.locator('#inputtext').input_value() == 'main draft'
        send('主线继续')
        wait(2)
        assert not mac.typed and mac.queued == [('POST', CARD, side, side, '旁聊继续'),
                                                 ('POST', CARD, None, mac.session, '主线继续')]
        page.evaluate('id=>pickSide(id)', side)
        wait(2)
        assert waiting() == ['旁聊继续'] and page.locator('#inputtext').input_value() == 'side draft'
        mac.say('user', '旁聊继续')
        wait(3)
        gone(waiting)
        assert page.locator('#chat .sst.ok').count() == 1
        mac.sides[0]['open'] = False
        wait(3)
        assert page.locator('#inputbar').is_hidden()
        send('closed')
        wait(2)
        assert not mac.typed and len(mac.queued) == 2

    browser.close()
print(f'{sum(results)} of {len(results)} checks passed')
sys.exit(0 if all(results) else 1)
