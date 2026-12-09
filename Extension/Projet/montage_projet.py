#!/usr/bin/env python3
"""SilenceCut, mode « Tout le projet » : Claude monte à partir de tous les rushs d'un événement Final Cut.

Lancé par le relais silencecut-bridge (hors sandbox) quand le panneau envoie un prompt (POST /projet) :

  montage_projet.py run <job.json>            transcrit, demande le montage à Claude, écrit le FCPXML, l'ouvre dans Final Cut
  montage_projet.py fcpxml <plan.json> <out>  (test) refait seulement le FCPXML d'un plan existant

Python système, bibliothèque standard seulement.

Étapes de `run` :
1. Rushs : tous les fichiers vidéo de <bibliothèque>.fcpbundle/<événement>/Original Media (liens vers les vrais fichiers).
2. Transcription mot à mot (ElevenLabs Scribe, clé ELEVEN_KEY), en cache.
3. Claude Code (claude -p) lit les transcriptions et le prompt, écrit plan.json : un projet par montage voulu.
4. Nettoyage automatique des hésitations dans chaque plan (euh, bégaiements, reprises, blancs), sauf "clean": false.
5. FCPXML 1.11 : un projet par montage, dans la même bibliothèque et le même événement, ouvert dans Final Cut.

L'avancement va dans status.json (stage, detail, et progress de 0 à 1 pendant la transcription et pendant
que Claude monte ), servi au panneau par le relais (GET /projet). Le détail dans <dossier du job>/log.txt.
"""
import json, math, os, re, sys, shutil, subprocess, hashlib, time, signal, unicodedata, threading
from concurrent.futures import ThreadPoolExecutor
from fractions import Fraction
from urllib.parse import quote

HOME = os.path.expanduser('~')
SHARED = os.path.join(HOME, 'Library/Application Support/SilenceCut')
HERE = os.path.dirname(os.path.realpath(__file__))
VIDEO_EXT = ('.mov', '.mp4', '.m4v', '.mts', '.mxf')
FILLERS = {'euh', 'heu', 'euhh', 'heuu', 'hum', 'hmm', 'hm', 'mmh', 'bah', 'beuh', 'ehm', 'em'}
GAP = 0.30          # blanc plus long entre deux mots : coupé
PAD_IN, PAD_OUT = 0.16, 0.14   # Scribe date le début d'un mot un peu tard (attaque des consonnes)
os.environ['PATH'] = ':'.join([os.path.join(HOME, '.local/bin'), '/opt/homebrew/bin', '/usr/local/bin',
                               os.environ.get('PATH', '/usr/bin:/bin')])


def load_env(path):
    out = {}
    if os.path.exists(path):
        for line in open(path):
            m = re.match(r'^\s*(?:export\s+)?([A-Z_][A-Z0-9_]*)\s*=\s*["\']?([^"\'#\n]*?)["\']?\s*(?:#.*)?$', line)
            if m:
                out[m.group(1)] = m.group(2).strip()
    return out


# Clé ElevenLabs : environnement, puis ~/Library/Application Support/SilenceCut/.env, puis le .env de setting-helper.
ENV = {**load_env(os.path.expanduser('~/Dev/setting-helper/.env')), **load_env(os.path.join(SHARED, '.env')),
       **{k: v for k, v in os.environ.items() if k.isupper()}}


def eleven_key():
    k = ENV.get('ELEVEN_KEY') or ENV.get('ELEVENLABS_API_KEY')
    if not k:
        raise RuntimeError(f"Pas de clé ElevenLabs : ajoute ELEVEN_KEY=... dans {os.path.join(SHARED, '.env')}")
    return k


def scribe_post(wav, model, lang='fra'):
    import urllib.request, uuid
    b = uuid.uuid4().hex
    parts = []
    for k, v in [('model_id', model), ('language_code', lang), ('timestamps_granularity', 'word'),
                 ('diarize', 'true'), ('tag_audio_events', 'false')]:
        parts.append(f'--{b}\r\nContent-Disposition: form-data; name="{k}"\r\n\r\n{v}\r\n'.encode())
    parts.append(f'--{b}\r\nContent-Disposition: form-data; name="file"; filename="a.wav"\r\nContent-Type: audio/wav\r\n\r\n'.encode()
                 + open(wav, 'rb').read() + b'\r\n')
    parts.append(f'--{b}--\r\n'.encode())
    req = urllib.request.Request('https://api.elevenlabs.io/v1/speech-to-text', data=b''.join(parts), method='POST',
                                 headers={'xi-api-key': eleven_key(), 'Content-Type': f'multipart/form-data; boundary={b}'})
    with urllib.request.urlopen(req, timeout=1200) as r:
        return json.load(r)


# ---------------------------------------------------------------- hésitations (repris du moteur montage-facecam)
def norm(w):
    w = unicodedata.normalize('NFD', w.lower().replace('’', "'"))
    return re.sub(r"[^a-z0-9']", '', ''.join(c for c in w if unicodedata.category(c) != 'Mn'))


KEEP_REP = {'tres', 'non', 'oui', 'nous', 'vous', 'si', 'plus', 'bien', 'vite'}
STOP = {norm(w) for w in """le la les l' un une des de du d' à au aux et ou que qu' qui on a en ce c'est il ils elle je j' tu
te t' me m' se s' ne n' pas plus mais pour par sur dans avec sans si est sont alors comme quand mon ma mes ton ta tes son sa
ses notre nos votre vos leur ce cet cette ces tout tous très y va vais vas fait""".split()}


def drop_stutters(ws):
    """« pour, pour bien vendre », « les trois, les trois meilleures » : on garde la dernière prise."""
    toks = [norm(w['w']) for w in ws]
    drop, i = set(), 0
    while i < len(ws):
        for n in (4, 3, 2, 1):
            if i + 2 * n <= len(ws) and toks[i:i + n] == toks[i + n:i + 2 * n] and all(toks[i:i + n]) \
                    and not (n == 1 and toks[i] in KEEP_REP) and ws[i + n]['a'] - ws[i + n - 1]['b'] < 2.5 \
                    and not re.search(r'[.?!…]$', ws[i + n - 1]['w']):
                drop.update(range(i, i + n)); i += n; break
        else:
            i += 1
    return [w for k, w in enumerate(ws) if k not in drop]


def drop_restarts(ws):
    """Reprises rapides (« et tu, et t'auras ») : 1 à 3 mots finis sur un mot outil, puis la même amorce reprise."""
    toks = [norm(w['w']) for w in ws]
    drop = set()
    for i in range(len(ws)):
        if i in drop or not toks[i]:
            continue
        for n in (3, 2, 1):
            r = i + n
            if r >= len(ws) or toks[r] != toks[i] or any(k in drop for k in range(i, r)):
                continue
            last = ws[r - 1]['w']
            if re.search(r'[.?!…:]$', last) or ws[r]['a'] - ws[r - 1]['b'] > 1.5:
                continue
            if not re.search(r'[,…-]$', last) and ws[r]['a'] - ws[r - 1]['b'] < 0.15:
                continue
            if toks[i:r] == toks[r:r + n]:
                continue
            if toks[r - 1] in STOP or n == 1:
                drop.update(range(i, r)); break
    return [w for k, w in enumerate(ws) if k not in drop]

LOG = None
STATUS = {}
CHILD = None        # process claude en cours, tué avec nous sur « Arrêter »


def on_term(*_):
    if CHILD and CHILD.poll() is None:
        try:
            os.killpg(CHILD.pid, signal.SIGTERM)
        except OSError:
            pass
    if STATUS.get('id'):
        status(done=True, ok=False, stage='Arrêté', detail='Arrêté.')
    os._exit(15)


def log(*a):
    line = ' '.join(str(x) for x in a)
    print(line, flush=True)
    if LOG:
        with open(LOG, 'a') as fh:
            fh.write(time.strftime('%H:%M:%S ') + line + '\n')


STATUS_LOCK = threading.Lock()   # les transcriptions en parallèle écrivent l'avancement en même temps


def status(**kw):
    with STATUS_LOCK:
        STATUS.update(kw, updatedAt=time.strftime('%Y-%m-%dT%H:%M:%S%z'))
        tmp = os.path.join(SHARED, f'status.json.{os.getpid()}.{threading.get_ident()}.tmp')
        with open(tmp, 'w') as fh:
            json.dump(STATUS, fh, ensure_ascii=False, indent=1)
        os.replace(tmp, os.path.join(SHARED, 'status.json'))


# ---------------------------------------------------------------- rushs
def probe(path):
    out = subprocess.run(['ffprobe', '-v', 'error', '-print_format', 'json', '-show_format', '-show_streams', path],
                         capture_output=True, text=True).stdout
    j = json.loads(out or '{}')
    v = next((s for s in j.get('streams', []) if s.get('codec_type') == 'video'), None)
    a = next((s for s in j.get('streams', []) if s.get('codec_type') == 'audio'), None)
    if not v:
        return None
    rate = snap_rate(v.get('avg_frame_rate') or v.get('r_frame_rate') or '25/1')
    w, h = int(v.get('width', 1920)), int(v.get('height', 1080))
    raw_w, raw_h = w, h                                   # dimensions du fichier, avant rotation
    rot = v.get('tags', {}).get('rotate') or next((str(int(d.get('rotation', 0))) for d in v.get('side_data_list', [])
                                                   if 'rotation' in d), '0')
    if rot.lstrip('-') in ('90', '270'):
        w, h = h, w
    tc = (v.get('tags', {}).get('timecode') or j.get('format', {}).get('tags', {}).get('timecode')
          or next((s.get('tags', {}).get('timecode') for s in j.get('streams', []) if s.get('tags', {}).get('timecode')), None))
    return {'duration': float(j.get('format', {}).get('duration') or v.get('duration') or 0), 'rate': rate,
            'lumix': is_lumix(path),
            'width': w, 'height': h, 'rawW': raw_w, 'rawH': raw_h, 'audio': bool(a), 'channels': int(a.get('channels', 2)) if a else 0,
            'audioRate': int(a.get('sample_rate', 48000)) if a else 48000, 'timecode': tc}


def is_lumix(path):
    """Rush tourné au Lumix : bloc Panasonic « PANA » dans l'en-tête du fichier (nom P1xxxxxx.MP4 sinon)."""
    try:
        with open(path, 'rb') as fh:
            head = fh.read(4 << 20)
        if b'PANA' in head and b'DC-' in head:
            return True
    except OSError:
        pass
    return bool(re.fullmatch(r'P\d{7}\.MP4', os.path.basename(path), re.I))


def is_dji(path):
    """Plan de drone DJI : nom DJI_xxxx, ou « DJI » dans l'en-tête du fichier (encodeur, marque)."""
    if os.path.basename(path).upper().startswith('DJI_'):
        return True
    try:
        with open(path, 'rb') as fh:
            head = fh.read(1 << 20)
        return b'DJI' in head and not is_lumix(path)
    except OSError:
        return False


def camera(path):
    """'lumix' (V-Log), 'dji' (D-Log M) ou None."""
    return 'lumix' if is_lumix(path) else 'dji' if is_dji(path) else None


# ---------------------------------------------------------------- intérieur / extérieur (Apple Vision)
EXT_TAGS = ('outdoor', 'sky', 'blue_sky', 'land', 'hill', 'mountain', 'grass', 'tree', 'plant', 'road', 'street', 'roof',
            'lamppost', 'flag', 'snow', 'field', 'garden', 'beach', 'sea', 'shore', 'cityscape', 'skyscraper', 'house_single')
INT_TAGS = ('interior_room', 'furniture', 'sofa', 'bed', 'bedroom', 'cabinet', 'appliance', 'kitchen_oven', 'kitchen', 'ceiling',
            'table', 'seat', 'chair', 'curtain', 'shelf', 'desk', 'office', 'bathroom', 'living_room', 'restaurant', 'car_seat')
SCENE_LOCK = threading.Lock()


def scene_binary():
    """Projet/scene.swift compilé une fois (et à chaque modification) dans ~/Library/Application Support/SilenceCut/bin."""
    src = os.path.join(HERE, 'scene.swift')
    h = hashlib.md5(open(src, 'rb').read()).hexdigest()[:10]
    b = os.path.join(SHARED, 'bin', f'scene-{h}')
    with SCENE_LOCK:
        if not os.path.exists(b):
            os.makedirs(os.path.dirname(b), exist_ok=True)
            r = subprocess.run(['swiftc', '-O', src, '-o', b], capture_output=True, text=True, errors='replace')
            if r.returncode:
                raise RuntimeError('compilation de scene.swift impossible : ' + r.stderr[-400:])
    return b


def scene_side(path, duration):
    """'interieur' ou 'exterieur' d'après Apple Vision sur 3 images du plan (en cas de doute : intérieur).
    Même règle que le studio (montage-facecam). En cache par fichier dans scene-side.json."""
    cache = os.path.join(SHARED, 'scene-side.json')
    st = os.stat(path)
    key = f'{path}|{st.st_size}|{int(st.st_mtime)}'
    with SCENE_LOCK:
        try:
            C = json.load(open(cache))
        except Exception:
            C = {}
    if key in C:
        return C[key]
    import tempfile
    ext = inn = 0.0
    with tempfile.TemporaryDirectory() as tmp:
        imgs = []
        for k in range(3):
            j = os.path.join(tmp, f'{k}.jpg')
            subprocess.run(['ffmpeg', '-v', 'error', '-y', '-ss', f'{(duration or 1) * (k + 1) / 4:.2f}', '-i', path,
                            '-frames:v', '1', '-vf', 'scale=480:-2', j], capture_output=True, stdin=subprocess.DEVNULL)
            if os.path.exists(j):
                imgs.append(j)
        if imgs:
            out = subprocess.run([scene_binary()] + imgs, capture_output=True, text=True, errors='replace').stdout
            for d in json.loads(out or '[]'):
                ext += max([d.get(t, 0) for t in EXT_TAGS] or [0])
                inn += max([d.get(t, 0) for t in INT_TAGS] or [0])
    side = 'exterieur' if ext > inn else 'interieur'
    with SCENE_LOCK:
        try:
            C = json.load(open(cache))
        except Exception:
            C = {}
        C[key] = side
        tmpf = cache + f'.{os.getpid()}.tmp'
        json.dump(C, open(tmpf, 'w'), ensure_ascii=False, indent=1)
        os.replace(tmpf, cache)
    return side


STD_RATES = [Fraction(24000, 1001), Fraction(24), Fraction(25), Fraction(30000, 1001), Fraction(30),
             Fraction(50), Fraction(60000, 1001), Fraction(60), Fraction(100), Fraction(120000, 1001), Fraction(120)]


def snap_rate(s):
    try:
        n, d = (s.split('/') + ['1'])[:2]
        r = Fraction(int(n), int(d) or 1)
    except ValueError:
        r = Fraction(25)
    return min(STD_RATES, key=lambda x: abs(float(x) - float(r)))


def tc_frames(tc, rate):
    """Timecode de départ du fichier -> nombre d'images (drop frame géré pour 29,97 / 59,94)."""
    if not tc:
        return 0
    m = re.match(r'(\d+):(\d+):(\d+)[:;.](\d+)', tc)
    if not m:
        return 0
    hh, mm, ss, ff = map(int, m.groups())
    nominal = round(float(rate))
    frames = ((hh * 60 + mm) * 60 + ss) * nominal + ff
    if ';' in tc and rate.denominator == 1001:
        drop = 2 if nominal == 30 else 4
        total_min = hh * 60 + mm
        frames -= drop * (total_min - total_min // 10)
    return frames


def list_media(event_dir):
    om = os.path.join(event_dir, 'Original Media')
    found = []
    for root, dirs, files in os.walk(om, followlinks=False):
        dirs[:] = [d for d in dirs if not d.startswith('.')]
        for f in sorted(files):
            if f.startswith('.') or not f.lower().endswith(VIDEO_EXT):
                continue
            real = os.path.realpath(os.path.join(root, f))
            if os.path.exists(real):
                found.append(real)
    seen, out = set(), []
    for p in found:
        if p not in seen:
            seen.add(p); out.append(p)
    return out


# ---------------------------------------------------------------- transcription
def transcribe(path, cache_dir):
    st = os.stat(path)
    key = hashlib.sha1(f'{path}|{st.st_size}|{int(st.st_mtime)}'.encode()).hexdigest()[:16]
    dst = os.path.join(cache_dir, key + '.json')
    if os.path.exists(dst):
        return json.load(open(dst))
    wav = os.path.join(cache_dir, key + '.wav')
    subprocess.run(['ffmpeg', '-v', 'error', '-y', '-i', path, '-map', '0:a:0', '-ac', '1', '-ar', '16000', wav],
                   check=True, capture_output=True)
    try:
        import urllib.error
        res = None
        for model in ('scribe_v2', 'scribe_v1'):
            try:
                res = scribe_post(wav, model); break
            except urllib.error.HTTPError as e:
                if e.code in (400, 422) and model == 'scribe_v2':
                    continue
                raise RuntimeError(f'ElevenLabs HTTP {e.code}')
    finally:
        os.path.exists(wav) and os.remove(wav)
    words = [{'w': w['text'].strip(), 'a': round(float(w['start']), 3), 'b': round(float(w['end']), 3),
              's': w.get('speaker_id')} for w in res.get('words', []) if w.get('type') == 'word' and w['text'].strip()]
    json.dump(words, open(dst, 'w'), ensure_ascii=False)
    return words


def phrases(words):
    """Lignes lisibles : coupe aux fins de phrase et aux blancs de plus de 0,7 s."""
    out, cur = [], []
    for i, w in enumerate(words):
        cur.append(w)
        nxt = words[i + 1] if i + 1 < len(words) else None
        if not nxt or re.search(r'[.?!…]$', w['w']) or nxt['a'] - w['b'] > 0.7:
            out.append(cur); cur = []
    return out


def write_transcript(name, info, words, path):
    head = (f"# {name}\nDurée {info['duration']:.2f} s · {info['width']}x{info['height']} · "
            f"{float(info['rate']):.3g} i/s · {'son' if info['audio'] else 'SANS SON'}\n"
            "# [début → fin] en secondes dans le fichier\n\n")
    lines = [f"[{p[0]['a']:.2f} → {p[-1]['b']:.2f}] {' '.join(w['w'] for w in p)}" for p in phrases(words)]
    open(path, 'w').write(head + ('\n'.join(lines) if lines else '(aucune parole)') + '\n')


# ---------------------------------------------------------------- nettoyage des hésitations
def pad_word(words, i):
    """Marge autour du mot i, sans mordre sur le mot d'avant ni celui d'après (même s'ils sont coupés)."""
    w = words[i]
    lo = w['a'] - PAD_IN
    if i > 0:
        lo = max(lo, min(w['a'], words[i - 1]['b'] + 0.02))
    hi = w['b'] + PAD_OUT
    if i + 1 < len(words):
        hi = min(hi, max(w['b'], words[i + 1]['a'] - 0.02))
    return lo, hi


def clean_pieces(start, end, words, dur, clean=True):
    """Un passage choisi par Claude -> morceaux sans euh, bégaiements, reprises ni blancs.
    La marge déborde du start/end de Claude : il donne le début exact du premier mot, sans marge le mot serait mangé."""
    idx = [i for i, w in enumerate(words) if w['b'] > start + 0.02 and w['a'] < end - 0.02]
    if not idx:
        return [(max(0, start), min(dur, end))]
    if not clean:
        a = min(start, pad_word(words, idx[0])[0])
        b = max(end, pad_word(words, idx[-1])[1])
        return [(max(0, a), min(dur, b))]
    inside = [words[i] for i in idx]
    kept = drop_restarts(drop_stutters(inside))
    kept = {id(w) for w in kept if norm(w['w']) not in FILLERS}
    if not kept:
        return []
    pieces = []
    for i in idx:
        if id(words[i]) not in kept:
            continue
        a, b = pad_word(words, i)
        if pieces and a - pieces[-1][1] < GAP - PAD_IN - PAD_OUT:
            pieces[-1][1] = max(pieces[-1][1], b)
        elif pieces and a <= pieces[-1][1]:
            pieces[-1][1] = max(pieces[-1][1], b)
        else:
            pieces.append([a, b])
    # un morceau collé au suivant (marge qui chevauche) : on coupe au milieu du blanc
    for i in range(len(pieces) - 1):
        if pieces[i][1] > pieces[i + 1][0]:
            mid = (pieces[i][1] + pieces[i + 1][0]) / 2
            pieces[i][1] = pieces[i + 1][0] = mid
    return [(max(0, a), min(dur, b)) for a, b in pieces if b - a > 0.08]


# ---------------------------------------------------------------- FCPXML
def t_str(frames, rate):
    """Nombre d'images -> temps rationnel FCPXML sur la grille de `rate`."""
    v = Fraction(frames) / rate
    return f'{v.numerator}/{v.denominator}s' if v.denominator != 1 else f'{v.numerator}s'


def esc(s):
    return (str(s).replace('&', '&amp;').replace('<', '&lt;').replace('>', '&gt;').replace('"', '&quot;'))


def file_url(p):
    return 'file://' + quote(p)


def seq_size(info):
    """Format de séquence standard d'après le rush tel qu'il se lit (rotation comprise) : 9:16 ou 16:9, 4K si le rush
    l'est. Final Cut refuse une séquence aux dimensions du capteur (2560x3840, 3968x5952…)."""
    w, h = info['width'], info['height']
    big = max(w, h) >= 3840
    return (2160, 3840) if h > w and big else (1080, 1920) if h > w else (3840, 2160) if big else (1920, 1080)


def chosen_format(size, rate):
    """Format choisi dans le panneau : ("2160x3840" | "auto", "25" | "29.97" | "auto") -> ((w, h) ou None, Fraction ou None)."""
    dims = None
    m = re.fullmatch(r'(\d+)x(\d+)', str(size or ''))
    if m:
        dims = (int(m.group(1)), int(m.group(2)))
    fr = {'23.976': Fraction(24000, 1001), '29.97': Fraction(30000, 1001), '59.94': Fraction(60000, 1001)}.get(str(rate))
    if fr is None and re.fullmatch(r'\d+', str(rate or '')):
        fr = Fraction(int(rate))
    return dims, fr


def asset_dims(info):
    """Dimensions déclarées pour un rush : celles du fichier, avant rotation."""
    return info.get('rawW', info['width']), info.get('rawH', info['height'])


# Valeur du paramètre « LUT » de l'effet LUT personnalisée de Final Cut (chemin du .cube encodé par Final Cut), relevée
# dans les favoris « VLog + interior », « VLog + exterior » et « DLog + exterior »
# (~/Library/Application Support/ProApps/Effects Presets). 1re LUT : conversion du log ; 2e : style intérieur / extérieur.
LUT_DATA = {
    'vlog': '*********A2eMb-gOLBoA11I*E61-*I4-kdM75NZQbBdPqtN743mMqVdRaJmJ0FoPr-M74xWOaJXR5AG**44c3wE1otHGqJtNKF-QaBcOLNZQh260J6YA6*-cUgAJGFiRKlgLl*rMaAnCK6mAXEmA42qMnVaMaInAK7XAKNYAX6lB4NaAXIuI43iMLBjPaZX63NAPqQUR4wUJXQkCEUF4WEdAXR7H2xFJ3c********-*E*********B********************Z***',
    'dlog': '*********9MeMb-gOLBoA11I*E61-*I4-kdM75NZQbBdPqtN743mMqVdRaJmJ0FoPr-M74xWOaJXR5AG**44c3wE1otHGqJtNKF-QaBcOLNZQh260J6YA6*-cUgAJGFiRKlgLl*gMHYtB1YnBHMpBa7XMK2qA16mCKJWMnJZCHAkBHRWMX6uHHFE62EhH4xb62o62FcY8H6rGIlDIJFO*********E2*********1E*******************6Y*',
    'exterieur': '*********AIeMb-gOLBoA11I*E61-*I4-kdM75NZQbBdPqtN743mMqVdRaJmJ0FoPr-M74xWOaJXR5AG**44c3wE1otHGqJtNKF-QaBcOLNZQh260J6YA6*-cUgAJGFiRKlgLl*vAn2kBX6oN13XBnQlB42pA1UnMK7WNX7aMHMqAnJYB4AuG2AU9G-1O4Ja7rAUIq3pMqIUFLVoNL7dPr662FcY8H6rGIlDIJFO*********E2*********1E*******************7U*',
    'interieur': '*********AIeMb-gOLBoA11I*E61-*I4-kdM75NZQbBdPqtN743mMqVdRaJmJ0FoPr-M74xWOaJXR5AG**44c3wE1otHGqJtNKF-QaBcOLNZQh260J6YA6*-cUgAJGFiRKlgLl*vAHQnAq6sMaEqA1FZMX-XN12oAKEqMX7XAKJZBq6rNH6uG2AU9G-1O4Ja7rAUIq3pMqIUGKtoNL7dPr662FcY8H6rGIlDIJFO*********E2*********1E*******************7U*',
}


def log_effects(n_res):
    """Effets des plans en log (Projet/effets_lumix.xml, copiés d'un export Final Cut) : 2 LUT personnalisées (conversion
    du log, puis style intérieur / extérieur à 80 %) et, pour la voix des Lumix, « Voice compressor » (+5 dB + Compressor)."""
    path = os.path.join(HERE, 'effets_lumix.xml')
    if not os.path.exists(path):
        log('effets_lumix.xml absent : plans en log sans LUT ni compresseur')
        return None
    ids = {'LUT': f'fx{n_res}', 'COMP': f'fx{n_res + 1}'}
    txt = re.sub(r'<!--.*?-->', '', open(path).read(), flags=re.S)
    txt = txt.replace('{LUT}', ids['LUT']).replace('{COMP}', ids['COMP'])
    blocks = re.findall(r'<effect [^>]*/>|<adjust-volume [^>]*/>|<filter-video .*?</filter-video>|<filter-audio .*?</filter-audio>',
                        txt, re.S)
    return {'resources': [b for b in blocks if b.startswith('<effect ')],
            'intrinsic': [b for b in blocks if b.startswith('<adjust-volume')],
            'luts': [b for b in blocks if b.startswith('<filter-video')],
            'audio': [b for b in blocks if b.startswith('<filter-audio')]}


def set_lut(block, key):
    """Bloc <filter-video> LUT personnalisée dont le .cube est remplacé par LUT_DATA[key]."""
    import base64
    def sub(m):
        oz = base64.b64decode(m.group(1)).decode()
        oz = re.sub(r'<dataValue>.*?</dataValue>', lambda _: f'<dataValue>{LUT_DATA[key]}</dataValue>', oz, flags=re.S)
        return f'<param name="LUT" key="3" value="{base64.b64encode(oz.encode()).decode()}"'
    return re.sub(r'<param name="LUT" key="3" value="([^"]+)"', sub, block)


def log_filters(info, effects):
    """(intrinsèques, filtres) d'un plan : Lumix = LUT V-Log + style intérieur ou extérieur + compresseur de voix ;
    drone DJI = LUT D-Log + style extérieur ; autre caméra : rien."""
    cam = info.get('cam')
    if not effects or cam not in ('lumix', 'dji'):
        return [], []
    conv, side = ('vlog', info.get('side') or 'interieur') if cam == 'lumix' else ('dlog', 'exterieur')
    luts = [set_lut(effects['luts'][0], conv), set_lut(effects['luts'][1], side)]
    if cam == 'lumix':
        return effects['intrinsic'], luts + effects['audio']
    return [], luts


def conform_xml(info, seq):
    """Remplir le cadre de la séquence. Rush tourné à la verticale (rotation 90°, Lumix 2:3 en 9:16) : importé en FCPXML,
    Final Cut le pose comme « Adapter » malgré « Remplir » (bandes en haut et en bas, vérifié le 09/12/2026), on ajoute
    l'agrandissement qui manque (x1,185 pour du 2:3 en 9:16)."""
    out = ['<adjust-conform type="fill"/>']
    if seq and info.get('rawW', info['width']) != info['width']:
        w, h = info['width'], info['height']
        sw, sh = seq
        k = max(sw / w, sh / h) / min(sw / w, sh / h)
        if k > 1.001:
            out.append(f'<adjust-transform scale="{k:.4f} {k:.4f}"/>')
    return out


def clip_xml(ref, media_name, info, part, offset, start, duration, effects, ind, lanes=(), seq=None):
    """Un asset-clip : rôle Hook / Body / CTA (vidéo et audio : la couleur du clip suit le rôle audio), cadre rempli,
    LUT des plans en log (Lumix, drone DJI), variantes empilées (lanes)."""
    role = f' videoRole="{esc(part)}" audioRole="{esc(part)}"' if part else ''
    intrinsic, filters = log_filters(info, effects)
    body = [ind + '  ' + x for x in conform_xml(info, seq) + intrinsic]
    body += list(lanes)
    body += [ind + '  ' + x for x in filters]
    return (f'{ind}<asset-clip ref="{ref}" name="{esc(os.path.splitext(media_name)[0])}" offset="{offset}" '
            f'start="{start}" duration="{duration}"{role} tcFormat="NDF">\n' + '\n'.join(body) + f'\n{ind}</asset-clip>')


def build_fcpxml(plan, media, library_path, event_name, size=None, rate=None):
    """media : nom -> {path, info}. Écrit un projet par entrée de plan['projects']. size / rate : format de séquence
    choisi dans le panneau (sinon d'après le premier rush)."""
    dims, fixed_rate = chosen_format(size, rate)
    used = {x['media'] for pr in plan['projects'] for c in pr['clips'] for x in [c] + c.get('variants', [])}
    formats, assets, res = {}, {}, []

    def fmt_id(w, h, rate):
        k = (w, h, rate)
        if k not in formats:
            formats[k] = f'r{len(formats) + 1}'
        return formats[k]

    for name in sorted(used):
        i = media[name]['info']
        fmt_id(*asset_dims(i), i['rate'])
    for n, name in enumerate(sorted(used)):
        assets[name] = f'a{n + 1}'

    for name in used:                                     # caméra (Lumix en V-Log, drone DJI en D-Log M)
        media[name]['info']['cam'] = camera(media[name]['path'])
    lumix = [n for n in used if media[n]['info']['cam'] == 'lumix']
    if lumix:                                             # Lumix : LUT de style intérieur ou extérieur selon la scène
        def side(n):
            try:
                return scene_side(media[n]['path'], media[n]['info'].get('duration'))
            except Exception as e:
                log(f'{n} : intérieur ou extérieur non déterminé ({e}), LUT intérieur')
                return 'interieur'
        with ThreadPoolExecutor(4) as ex:
            for n, sd in zip(lumix, ex.map(side, lumix)):
                media[n]['info']['side'] = sd
        log('Lumix : ' + ', '.join(f"{n} {media[n]['info']['side']}" for n in sorted(lumix)))
    log_used = any(media[n]['info']['cam'] for n in used)
    effects = log_effects(1) if log_used else None
    if effects:
        res.extend('    ' + e for e in effects['resources'])

    projects_xml = []
    for pr in plan['projects']:
        first = media[pr['clips'][0]['media']]['info']
        seq_rate = fixed_rate or first['rate']
        seq_dims = dims or seq_size(first)
        seq_fmt = fmt_id(*seq_dims, seq_rate)
        offset, spine = 0, []
        for c in pr['clips']:
            i = media[c['media']]['info']
            tc0 = tc_frames(i['timecode'], i['rate'])
            for k, (a, b) in enumerate(c['pieces']):
                fa = math.floor(a * i['rate'] + 1e-6)             # début arrondi vers l'avant : on ne rogne pas le mot
                nd = max(1, math.ceil((b - fa / i['rate']) * seq_rate - 1e-6))   # durée sur la grille du projet
                start = t_str(tc0 + fa, i['rate'])
                lanes = []
                if k == 0:
                    # Variantes de ce passage : chacune dans son scénario connecté, une piste au-dessus de l'autre,
                    # calée sur le début du passage principal (offset dans le temps du clip parent).
                    for lane, v in enumerate(c.get('variants', []), 1):
                        vi = media[v['media']]['info']
                        vtc = tc_frames(vi['timecode'], vi['rate'])
                        inner, vo = [], 0
                        for va, vb in v['pieces']:
                            vfa = math.floor(va * vi['rate'] + 1e-6)
                            vd = max(1, math.ceil((vb - vfa / vi['rate']) * seq_rate - 1e-6))
                            inner.append(clip_xml(assets[v['media']], v['media'], vi, v.get('part'),
                                                  t_str(vo, seq_rate), t_str(vtc + vfa, vi['rate']),
                                                  t_str(vd, seq_rate), effects, '            ', seq=seq_dims))
                            vo += vd
                        lanes.append(f'          <spine lane="{lane}" offset="{start}">\n' + '\n'.join(inner)
                                     + '\n          </spine>')
                spine.append(clip_xml(assets[c['media']], c['media'], i, c.get('part'), t_str(offset, seq_rate),
                                      start, t_str(nd, seq_rate), effects, '        ', lanes, seq_dims))
                offset += nd
        projects_xml.append(
            f'      <project name="{esc(pr["name"])}">\n'
            f'       <sequence format="{seq_fmt}" duration="{t_str(offset, seq_rate)}" tcStart="0s" tcFormat="NDF" '
            f'audioLayout="stereo" audioRate="48k">\n        <spine>\n' + '\n'.join(spine) +
            '\n        </spine>\n       </sequence>\n      </project>')

    for (w, h, rate), fid in formats.items():
        res.append(f'    <format id="{fid}" frameDuration="{t_str(1, rate)}" width="{w}" height="{h}" '
                   f'colorSpace="1-1-1 (Rec. 709)"/>')
    for name, aid in assets.items():
        m = media[name]; i = m['info']
        tc0 = tc_frames(i['timecode'], i['rate'])
        audio = (f' hasAudio="1" audioSources="1" audioChannels="{i["channels"]}" audioRate="{i["audioRate"]}"'
                 if i['audio'] else '')
        res.append(f'    <asset id="{aid}" name="{esc(os.path.splitext(name)[0])}" start="{t_str(tc0, i["rate"])}" '
                   f'duration="{t_str(int(i["duration"] * i["rate"]), i["rate"])}" hasVideo="1"{audio} '
                   f'format="{fmt_id(*asset_dims(i), i["rate"])}">\n'
                   f'      <media-rep kind="original-media" src="{file_url(m["path"])}"/>\n    </asset>')

    lib = f' location="{file_url(library_path.rstrip("/") + "/")}"' if library_path else ''
    return ('<?xml version="1.0" encoding="UTF-8"?>\n<!DOCTYPE fcpxml>\n<fcpxml version="1.11">\n  <resources>\n'
            + '\n'.join(res) + f'\n  </resources>\n  <library{lib}>\n    <event name="{esc(event_name)}">\n'
            + '\n'.join(projects_xml) + '\n    </event>\n  </library>\n</fcpxml>\n')


# ---------------------------------------------------------------- plan
# Partie du montage -> rôle vidéo Final Cut (chaque rôle a sa couleur dans la timeline).
PARTS = {'hook': 'Hook', 'body': 'Body', 'corps': 'Body', 'cta': 'CTA', 'call to action': 'CTA', 'broll': 'B-roll',
         'b-roll': 'B-roll'}


def check_plan(plan, media):
    """Garde les clips valides, renvoie la liste des problèmes."""
    problems = []
    if not isinstance(plan.get('projects'), list) or not plan['projects']:
        raise ValueError('plan.json ne contient aucun projet')
    lower = {k.lower(): k for k in media}
    for pr in plan['projects']:
        pr['name'] = str(pr.get('name') or 'Montage Claude').strip()[:120]
        def valid(c):
            name = lower.get(str(c.get('media', '')).lower()) or lower.get(os.path.basename(str(c.get('media', ''))).lower())
            if not name:
                problems.append(f"{pr['name']} : rush inconnu « {c.get('media')} »"); return None
            dur = media[name]['info']['duration']
            try:
                a, b = max(0.0, float(c['start'])), min(dur, float(c['end']))
            except (KeyError, TypeError, ValueError):
                problems.append(f"{pr['name']} : bornes illisibles sur {name}"); return None
            if b - a < 0.1:
                problems.append(f"{pr['name']} : passage vide sur {name} ({a:.2f} → {b:.2f})"); return None
            return {'media': name, 'start': a, 'end': b, 'clean': c.get('clean', pr.get('clean', True)),
                    'part': PARTS.get(str(c.get('part') or '').strip().lower())}

        ok = []
        for c in pr.get('clips', []):
            v = valid(c)
            if v:
                # variantes : autres prises possibles de ce passage (autre hook, autre CTA), empilées au-dessus
                v['variants'] = [x for x in (valid(w) for w in c.get('variants') or [] if isinstance(w, dict)) if x]
                for x in v['variants']:
                    x['part'] = x['part'] or v['part']          # une variante de hook reste un hook
                ok.append(v)
        pr['clips'] = ok
    plan['projects'] = [p for p in plan['projects'] if p['clips']]
    if not plan['projects']:
        raise ValueError('aucun projet utilisable dans plan.json : ' + '; '.join(problems[:5]))
    return problems


def apply_cleaning(plan, media, words):
    for pr in plan['projects']:
        for c in pr['clips']:
            for x in [c] + c.get('variants', []):
                dur = media[x['media']]['info']['duration']
                x['pieces'] = clean_pieces(x['start'], x['end'], words.get(x['media'], []), dur, x['clean'])
            c['variants'] = [v for v in c.get('variants', []) if v['pieces']]
        pr['clips'] = [c for c in pr['clips'] if c['pieces']]
        pr['duration'] = round(sum(b - a for c in pr['clips'] for a, b in c['pieces']), 2)


# ---------------------------------------------------------------- Claude
def attach_files(job, workdir):
    """Copie les fichiers joints au prompt dans fichiers/ du job, où Claude peut les lire."""
    out = []
    for src in job.get('files') or []:
        if not os.path.isfile(src):
            log('fichier joint introuvable :', src)
            continue
        os.makedirs(os.path.join(workdir, 'fichiers'), exist_ok=True)
        base, ext = os.path.splitext(os.path.basename(src))
        name, n = base + ext, 2
        while name in out:
            name, n = f'{base} ({n}){ext}', n + 1
        try:
            shutil.copy2(src, os.path.join(workdir, 'fichiers', name))
        except OSError as e:
            log('fichier joint illisible :', src, e)
            continue
        out.append(name)
    return out


def ask_claude(job, workdir, names, on_progress=None):
    system = open(os.path.join(HERE, 'montage_projet.md')).read()
    listing = '\n'.join(f'- transcripts/{os.path.splitext(n)[0]}.txt  (rush « {n} »)' for n in names)
    attached = attach_files(job, workdir)
    extra = ''
    if attached:
        extra = ("Fichiers joints par Nathan à sa demande (lis-les tous avec Read avant d'écrire le plan) :\n"
                 + '\n'.join(f'- fichiers/{n}' for n in attached) + '\n\n')
    prompt = (f"Demande de Nathan, depuis Final Cut (événement « {job.get('event')} », projet ouvert "
              f"« {job.get('project') or '-'} ») :\n\n{job['prompt'].strip()}\n\n{extra}"
              f"Rushs de l'événement ({len(names)}), un fichier de transcription par rush dans ce dossier :\n{listing}\n\n"
              "Lis rushs.json puis les transcriptions, et écris plan.json comme décrit dans tes instructions.")
    # Comme le reste de SilenceCut : Opus en effort moyen, abonnement Claude (jamais une clé API), sans réglages ni MCP.
    # Claude ne peut que lire les transcriptions et écrire plan.json dans le dossier du job.
    cmd = ['claude', '-p', prompt, '--model', 'opus', '--effort', 'medium', '--append-system-prompt', system,
           '--tools', 'Read,Write,Edit,Glob,Grep', '--allowedTools', 'Read', 'Write', 'Edit', 'Glob', 'Grep',
           '--permission-mode', 'acceptEdits', '--strict-mcp-config', '--setting-sources', '',
           '--disable-slash-commands', '--no-session-persistence', '--output-format', 'stream-json', '--verbose']
    log('claude -p … (cwd', workdir + ')')
    global CHILD
    env = {k: v for k, v in os.environ.items() if k != 'ANTHROPIC_API_KEY'}
    p = CHILD = subprocess.Popen(cmd, cwd=workdir, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                                 start_new_session=True, env=env)
    # Avancement réel lu dans le flux de Claude : les transcriptions qu'il a ouvertes (jusqu'à 85 %),
    # puis l'écriture de plan.json (90 %). Les fichiers joints comptent avec les transcriptions.
    stems = {os.path.splitext(n)[0] for n in names}
    to_read = len(stems) + len(attached)
    seen, wrote = set(), [False]
    errbuf = []
    reader = threading.Thread(target=lambda: errbuf.append(p.stderr.read()), daemon=True)
    reader.start()
    timed_out = []

    def kill():
        timed_out.append(True)
        os.killpg(p.pid, signal.SIGTERM)
    killer = threading.Timer(45 * 60, kill)
    killer.start()
    res, lines = {}, []
    try:
        for line in p.stdout:
            lines.append(line)
            try:
                ev = json.loads(line)
            except json.JSONDecodeError:
                continue
            if ev.get('type') == 'result':
                res = ev
            if ev.get('type') != 'assistant':
                continue
            for c in (ev.get('message') or {}).get('content') or []:
                if c.get('type') != 'tool_use':
                    continue
                f = str((c.get('input') or {}).get('file_path') or '')
                if c.get('name') == 'Read':
                    folder = os.path.basename(os.path.dirname(f))
                    if folder in ('transcripts', 'fichiers'):
                        seen.add(folder + '/' + os.path.basename(f))
                elif c.get('name') in ('Write', 'Edit') and os.path.basename(f) == 'plan.json':
                    wrote[0] = True
            if on_progress:
                k = min(len(seen), to_read)
                if wrote[0]:
                    on_progress(0.9, 'Écriture du plan')
                else:
                    on_progress(0.05 + 0.8 * k / max(to_read, 1), f'Lecture des transcriptions : {k} / {to_read}')
        p.wait()
    finally:
        killer.cancel()
        reader.join(5)
    err = ''.join(errbuf)
    out = ''.join(lines)
    if timed_out:
        raise RuntimeError('Claude a mis plus de 45 min')
    open(os.path.join(workdir, 'claude-output.json'), 'w').write(json.dumps(res, ensure_ascii=False) if res else out)
    if err.strip():
        log('stderr claude :', err[-1500:])
    if p.returncode or res.get('is_error'):
        raise RuntimeError('Claude a échoué : ' + str(res.get('result') or err or out)[-400:])
    return res


# ---------------------------------------------------------------- run
def cmd_run(job_path):
    global LOG
    signal.signal(signal.SIGTERM, on_term)
    job = json.load(open(job_path))
    jid = job['id']
    workdir = os.path.join(SHARED, 'projets', jid)
    os.makedirs(os.path.join(workdir, 'transcripts'), exist_ok=True)
    os.makedirs(os.path.join(workdir, 'mots'), exist_ok=True)
    LOG = os.path.join(workdir, 'log.txt')
    STATUS.update(id=jid, prompt=job['prompt'], done=False, ok=False, projects=[], workdir=workdir)
    try:
        lib = job.get('libraryPath') or ''
        event_dir = job.get('eventPath') or os.path.join(lib, job.get('event', ''))
        if not os.path.isdir(event_dir):
            raise RuntimeError(f"Dossier de l'événement introuvable : {event_dir}")
        status(stage='Recherche des rushs', detail=job.get('event', ''), progress=None)
        paths = list_media(event_dir)
        if not paths:
            raise RuntimeError(f"Aucun rush vidéo dans l'événement « {job.get('event')} ».")
        media = {}
        for p in paths:
            info = probe(p)
            if not info:
                continue
            name = os.path.basename(p)
            if name in media:                                      # même nom dans deux dossiers
                name = f"{os.path.basename(os.path.dirname(p))}-{name}"
            media[name] = {'path': p, 'info': info}
        log(len(media), 'rushs :', ', '.join(media))

        cache = os.path.join(SHARED, 'projets', 'cache')
        os.makedirs(cache, exist_ok=True)
        words, done = {}, [0, 0.0]
        speaking = [n for n in media if media[n]['info']['audio']]
        total = sum(max(media[n]['info']['duration'], 1) for n in speaking) or 1   # barre au prorata des durées
        status(stage='Transcription', detail=f'0 / {len(speaking)} rushs', progress=0.0)

        def one(n):
            try:
                w = transcribe(media[n]['path'], cache)
            except Exception as e:                                   # noqa: BLE001
                log('transcription impossible', n, e); w = []
            with STATUS_LOCK:
                done[0] += 1
                done[1] += max(media[n]['info']['duration'], 1)
            status(stage='Transcription', detail=f'{done[0]} / {len(speaking)} rushs', progress=min(done[1] / total, 1))
            return n, w

        with ThreadPoolExecutor(4) as ex:
            for n, w in ex.map(one, speaking):
                words[n] = w
        for n, m in media.items():
            stem = os.path.splitext(n)[0]
            write_transcript(n, m['info'], words.get(n, []), os.path.join(workdir, 'transcripts', stem + '.txt'))
            json.dump([[w['w'], w['a'], w['b']] for w in words.get(n, [])],
                      open(os.path.join(workdir, 'mots', stem + '.json'), 'w'), ensure_ascii=False)
        json.dump([{'media': n, 'duree': round(m['info']['duration'], 2), 'son': m['info']['audio'],
                    'format': f"{m['info']['width']}x{m['info']['height']}", 'mots': len(words.get(n, []))}
                   for n, m in media.items()], open(os.path.join(workdir, 'rushs.json'), 'w'), ensure_ascii=False, indent=1)

        status(stage='Claude prépare le montage', detail=f'{len(media)} rushs transcrits', progress=0.0)
        plan_path = os.path.join(workdir, 'plan.json')
        if os.path.exists(plan_path):
            os.remove(plan_path)
        res = ask_claude(job, workdir, list(media),
                         on_progress=lambda f, d: status(stage='Claude prépare le montage', detail=d, progress=f))
        if not os.path.exists(plan_path):
            raise RuntimeError("Claude n'a pas écrit de plan : " + str(res.get('result', ''))[-300:])
        plan = json.load(open(plan_path))
        problems = check_plan(plan, media)
        for p in problems:
            log('plan :', p)

        status(stage='Coupes et nettoyage', detail=f"{len(plan['projects'])} montages", progress=None)
        apply_cleaning(plan, media, words)
        json.dump(plan, open(os.path.join(workdir, 'plan-final.json'), 'w'), ensure_ascii=False, indent=1)
        xml = build_fcpxml(plan, media, lib, job.get('event') or os.path.basename(event_dir),
                           size=job.get('size'), rate=job.get('rate'))
        safe = re.sub(r'[^\w\- ]+', '', job.get('event') or 'montage').strip() or 'montage'
        out = os.path.join(workdir, f'{safe} - SilenceCut.fcpxml')
        open(out, 'w').write(xml)

        status(stage='Import dans Final Cut', detail=os.path.basename(out))
        if not os.environ.get('SILENCECUT_NO_OPEN'):
            subprocess.run(['open', '-b', job.get('finalCut') or 'com.apple.FinalCutApp', out], check=False)
        summary = str(plan.get('summary') or res.get('result') or '').strip()
        status(done=True, ok=True, stage='Terminé', fcpxml=out, problems=problems, summary=summary[:1200],
               detail=f"{len(plan['projects'])} projet(s) envoyé(s) dans « {job.get('event')} »",
               projects=[{'name': p['name'], 'duration': p['duration']} for p in plan['projects']])
        log('OK', out)
    except Exception as e:                                           # noqa: BLE001
        log('ERREUR', repr(e))
        status(done=True, ok=False, stage='Erreur', detail=str(e)[:600])
        raise SystemExit(1)


def cmd_fcpxml(plan_path, out):
    plan = json.load(open(plan_path))
    media = {}
    for pr in plan['projects']:
        for c in pr['clips']:
            media.setdefault(os.path.basename(c['path']), {'path': c['path'], 'info': probe(c['path'])})
            c['media'] = os.path.basename(c['path'])
            c.setdefault('pieces', [(c['start'], c['end'])])
    open(out, 'w').write(build_fcpxml(plan, media, plan.get('library', ''), plan.get('event', 'Test')))
    print(out)


if __name__ == '__main__':
    if len(sys.argv) >= 3 and sys.argv[1] == 'run':
        cmd_run(sys.argv[2])
    elif len(sys.argv) >= 4 and sys.argv[1] == 'fcpxml':
        cmd_fcpxml(sys.argv[2], sys.argv[3])
    else:
        print(__doc__); sys.exit(2)
