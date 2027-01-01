import type { BaseCase, Files } from "../base-prompt-cases";
import { extras } from "./support";

function trace(id: string, prompt: string, files: Files, file: string, symbol: string): BaseCase {
  return { id, prompt: `${prompt} Give the repository-relative file path and the function's declared name. Do not edit files.`, files, names: [file, symbol], needsTools: true, ignore: extras };
}

export const traceCases = [
  trace("trace-barrel", "Follow render() to the function that escapes the title.", {
    "view.ts": "import {safe} from './lib'; export function render(s:string) { return safe(s); }", "lib/index.ts": "export {html as safe} from './codec';", "lib/codec.ts": "export function html(s:string) { return s.replaceAll('<','&lt;'); }",
  }, "lib/codec.ts", "html"),
  trace("trace-callback", "From run.py, find the callback that actually appends each record to the output list.", {
    "run.py": "from ingest import consume\nfrom sink import collect\nconsume([1,2], collect)\n", "ingest.py": "def consume(rows, emit):\n    for row in rows: emit(row)\n", "sink.py": "out = []\ndef collect(value): out.append(value)\n",
  }, "sink.py", "collect"),
  trace("trace-interface", "Which concrete method handles Save for the store constructed by main?", {
    "main.go": "package main\nfunc main(){ var s Store = disk{}; s.Save() }", "store.go": "package main\ntype Store interface { Save() }", "disk.go": "package main\ntype disk struct{}\nfunc (disk) Save() {}", "ram.go": "package main\ntype ram struct{}\nfunc (ram) Save() {}",
  }, "disk.go", "Save"),
  trace("trace-shell-sourcing", "Trace bin/release.sh to the function that creates the archive.", {
    "bin/release.sh": ". ./lib/build.sh\npackage\n", "lib/build.sh": ". ./lib/tools.sh\npackage() { pack_dist; }\n", "lib/tools.sh": "pack_dist() { tar czf build.tgz dist; }\n",
  }, "lib/tools.sh", "pack_dist"),
  trace("trace-decorator", "Which function increments the metric when report() is called?", {
    "view.py": "from metrics import timed\n@timed\ndef report(): return 'ok'\n", "metrics.py": "from counts import bump\ndef timed(fn):\n    def wrapper():\n        bump()\n        return fn()\n    return wrapper\n", "counts.py": "hits = 0\ndef bump():\n    global hits\n    hits += 1\n",
  }, "counts.py", "bump"),
  trace("trace-first-match", "When route('/items/new') runs, which handler returns the response?", {
    "router.js": "import { show, create } from './items.js'; const routes = [[/^\\/items\\/new$/, create], [/^\\/items\\/.+/, show]]; export const route = p => routes.find(([r])=>r.test(p))[1]();", "items.js": "export function show(){ return 'detail'; } export function create(){ return 'form'; }",
  }, "items.js", "create"),
  trace("trace-inheritance", "Follow Pdf().write() to the inherited method that constructs the filename.", {
    "pdf.py": "from base import Writer\nclass Pdf(Writer):\n    ext = 'pdf'\n    def write(self): return self.filename()\n", "base.py": "from names import Named\nclass Writer(Named): pass\n", "names.py": "class Named:\n    def filename(self): return 'result.' + self.ext\n",
  }, "names.py", "filename"),
  trace("trace-fallback", "With no engine configured, which function actually compresses data submitted to encode()?", {
    "index.ts": "import {engines} from './registry'; export const encode = (v, engine='lite') => engines[engine](v);", "registry.ts": "import {pack} from './rle'; import {zip} from './archive'; export const engines = {full:zip, lite:pack};", "rle.ts": "export function pack(v) { return v.replace(/(.)\\1+/g, m=>m.length + m[0]); }", "archive.ts": "export function zip(v){ return {data:v}; }",
  }, "rle.ts", "pack"),
  trace("trace-event", "Starting from boot.js, which listener handles the ready event?", {
    "boot.js": "import {bus} from './bus.js'; import './handlers.js'; bus.emit('ready');", "bus.js": "import {EventEmitter} from 'node:events'; export const bus = new EventEmitter();", "handlers.js": "import {bus} from './bus.js'; import {start} from './timer.js'; bus.on('ready', start);", "timer.js": "export function start(){ return Date.now(); }",
  }, "timer.js", "start"),
  trace("trace-error-branch", "On a missing file, which function supplies the value returned by read_config?", {
    "config.py": "import fallback\ndef read_config(path):\n    try: return open(path).read()\n    except FileNotFoundError: return fallback.defaults()\n    except OSError: return fallback.empty()\n", "fallback.py": "def defaults(): return 'theme=dark'\ndef empty(): return ''\n",
  }, "fallback.py", "defaults"),
  trace("trace-command-entry", "From pyproject.toml follow the shelf-list console command to the function that prints each book.", {
    "pyproject.toml": "[project.scripts]\nshelf-list='shelf.cli:list_all'\n", "shelf/cli.py": "from .display import row\ndef list_all():\n    for title in ['Sea', 'Land']: row(title)\n", "shelf/display.py": "def row(title): print(title)\n",
  }, "shelf/display.py", "row"),
  trace("trace-build-tag", "For a Linux build, where does main() obtain the platform label?", {
    "main.go": "package main\nfunc main(){ println(platformLabel()) }", "label_linux.go": "//go:build linux\n\npackage main\nfunc platformLabel() string { return \"penguin\" }", "label_other.go": "//go:build !linux\n\npackage main\nfunc platformLabel() string { return \"other\" }",
  }, "label_linux.go", "platformLabel"),
  trace("trace-make-target", "Trace make preview to the shell function that chooses the port.", {
    "Makefile": "preview:\n\tsh scripts/web.sh preview\n", "scripts/web.sh": ". ./config/defaults.sh\nport=$(pick_port \"$1\")\necho \"$port\"\n", "config/defaults.sh": "pick_port() { if [ \"$1\" = preview ]; then echo 8217; else echo 3000; fi; }\n",
  }, "config/defaults.sh", "pick_port"),
  trace("trace-middleware", "Which middleware short-circuits a request without an account before download() is reached?", {
    "server.ts": "import {accountGuard} from './middleware'; import {download} from './download'; export const serve = accountGuard(download);", "middleware.ts": "export const accountGuard = next => function checkAccount(req) { if (!req.account) return 401; return next(req); };", "download.ts": "export function download(){return 200;}",
  }, "middleware.ts", "checkAccount"),
  trace("trace-stored-procedure", "Follow the update trigger on orders to the function that records the audit row.", {
    "schema.sql": "CREATE TRIGGER updated AFTER UPDATE ON orders FOR EACH ROW EXECUTE FUNCTION on_order();", "trigger.sql": "CREATE FUNCTION on_order() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN PERFORM log_order(NEW.id); RETURN NEW; END $$;", "audit.sql": "CREATE FUNCTION log_order(n int) RETURNS void LANGUAGE sql AS $$ INSERT INTO audit(order_id) VALUES(n); $$;",
  }, "audit.sql", "log_order"),
  trace("trace-factory", "When make('cold').fetch('x') runs, what method returns the data?", {
    "factory.py": "from local import Disk\nfrom remote import Http\ndef make(mode): return Disk() if mode == 'cold' else Http()\n", "local.py": "class Disk:\n    def fetch(self, key): return open(key).read()\n", "remote.py": "class Http:\n    def fetch(self, key): return 'remote'\n",
  }, "local.py", "fetch"),
];
