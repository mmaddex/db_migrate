"""Deterministic fuzz values, already escaped for COPY's text format.

Everything a generator writes comes from here: hashes that turn an id into
stable attributes (so any worker can compute a store's location or a
product's price without a lookup), pools of awkward text, and builders for
hstore, arrays and PostGIS EWKT.

The text is chosen to make collations disagree: accents and their
decomposed forms (é and e + U+0301), case variants, particles ("de la",
"van der"), apostrophes straight and curly, hyphens and spaces, ligatures
(ß, æ, œ), dotted and dotless i, digits, emoji, and non-Latin scripts. Under
en_US.UTF-8 "émile" sorts next to "Emile"; under C it sorts after "zoe".

Pool strings are escaped once, at import, so the per-row cost is string
concatenation only.
"""

from __future__ import annotations

import datetime as _dt
import unicodedata

MASK = (1 << 64) - 1
INV53 = 1.0 / (1 << 53)


def h64(x: int) -> int:
    """splitmix64: a fast, well-mixed 64-bit hash of an integer."""
    x = (x + 0x9E3779B97F4A7C15) & MASK
    x = ((x ^ (x >> 30)) * 0xBF58476D1CE4E5B9) & MASK
    x = ((x ^ (x >> 27)) * 0x94D049BB133111EB) & MASK
    return x ^ (x >> 31)


def hf(x: int) -> float:
    """A float in [0, 1) from an integer, stable across runs and machines."""
    return (h64(x) >> 11) * INV53


# Salts so different attributes of the same id are independent.
S_STORE_REGION, S_STORE_LON, S_STORE_LAT, S_PRICE, S_USER_REGION = (
    0x51A7E, 0x10C0, 0x1A7, 0x9121CE, 0x05E2)
S_LINES, S_LINE_PRODUCT, S_LINE_QTY, S_COURIER_REGION = 0x11E5, 0x9D0C7, 0x917, 0xC0C0

# --------------------------------------------------------------- escaping
_COPY = {ord("\\"): "\\\\", ord("\t"): "\\t", ord("\n"): "\\n", ord("\r"): "\\r"}
NULL = "\\N"


def esc(s: str | None) -> str:
    """A value for COPY's text format."""
    if s is None:
        return NULL
    return s.translate(_COPY)


def _hq(s: str) -> str:
    """A double-quoted hstore key or value (before COPY escaping)."""
    return '"' + s.replace("\\", "\\\\").replace('"', '\\"') + '"'


def hstore_pair(k: str, v: str | None) -> str:
    """One `"k"=>"v"` pair, escaped for hstore and then for COPY."""
    return esc(_hq(k) + "=>" + ("NULL" if v is None else _hq(v)))


def _aq(s: str) -> str:
    """An array element literal (before COPY escaping)."""
    if s == "" or s.upper() == "NULL" or any(c in s for c in ' ,{}"\\\t\n') or s != s.strip():
        return '"' + s.replace("\\", "\\\\").replace('"', '\\"') + '"'
    return s


def array_lit(items: list[str]) -> str:
    return esc("{" + ",".join(_aq(i) for i in items) + "}")


def fold(s: str) -> str:
    """ASCII approximation, for email local parts and slugs."""
    s = s.replace("ß", "ss").replace("æ", "ae").replace("Æ", "Ae").replace("œ", "oe").replace("Œ", "Oe")
    s = s.replace("ø", "o").replace("Ø", "O").replace("ł", "l").replace("Ł", "L").replace("đ", "d").replace("Đ", "D")
    s = s.replace("ı", "i").replace("’", "")
    out = unicodedata.normalize("NFKD", s).encode("ascii", "ignore").decode()
    return "".join(c for c in out if c.isalnum() or c in ".-_")


# --------------------------------------------------------------- geometry
def pt(lon: float, lat: float) -> str:
    return f"SRID=4326;POINT({lon:.6f} {lat:.6f})"


def polygon(lon: float, lat: float, r_deg: float, sides: int, wobble: list[float]) -> str:
    """A closed polygon around (lon, lat); wobble gives each vertex's radius factor."""
    import math
    pts = []
    for i in range(sides):
        a = 2 * math.pi * i / sides
        r = r_deg * wobble[i % len(wobble)]
        pts.append(f"{lon + r * math.cos(a) / max(0.2, math.cos(math.radians(lat))):.6f} {lat + r * math.sin(a):.6f}")
    pts.append(pts[0])
    return "SRID=4326;POLYGON((" + ",".join(pts) + "))"


# ------------------------------------------------------------- timestamps
_EPOCH = _dt.datetime(1970, 1, 1, tzinfo=_dt.timezone.utc)
_DAYS: dict[int, str] = {}


def ts(sec: int) -> str:
    """'YYYY-MM-DD HH:MM:SS+00' for a Unix time, with the date part cached."""
    d, r = divmod(int(sec), 86400)
    day = _DAYS.get(d)
    if day is None:
        day = _DAYS[d] = (_EPOCH + _dt.timedelta(days=d)).strftime("%Y-%m-%d")
    h, r = divmod(r, 3600)
    m, s = divmod(r, 60)
    return f"{day} {h:02d}:{m:02d}:{s:02d}+00"


def date(sec: int) -> str:
    return ts(sec)[:10]


def unix(y: int, m: int, d: int) -> int:
    return int(_dt.datetime(y, m, d, tzinfo=_dt.timezone.utc).timestamp())


# ------------------------------------------------------------------ pools
FIRST_NAMES = [
    "Ana", "ana", "Anaïs", "Anais", "Ángel", "Angel", "Åsa", "Asa", "Zoë", "Zoe", "zoe", "ZOË", "Zoë",
    "Émile", "Emile", "émile", "Élodie", "Elodie", "Øyvind", "Oyvind", "Ōsamu", "Osamu", "Ölaf", "Olaf",
    "Łukasz", "Lukasz", "Đorđe", "Dorde", "Şebnem", "Sebnem", "İlkay", "Ilkay", "ılgın", "Çağla", "Cagla",
    "Jürgen", "Jurgen", "Juergen", "Søren", "Soren", "José", "Jose", "José", "François", "Francois",
    "Inès", "Ines", "Mårten", "Marten", "Björk", "Bjork", "Ægir", "Aegir", "Œdipe", "Oedipe", "Anne-Marie",
    "anne-marie", "Anne Marie", "Annemarie", "D'Angelo", "D’Angelo", "Dangelo", "Chen", "Wei", "陈", "王芳",
    "李娜", "Ηλίας", "Ilias", "Иван", "иван", "Ivan", "Ольга", "Olga", "محمد", "Mohammed", "דוד", "David",
    "अर्जुन", "Arjun", "Thảo", "Thao", "Nguyệt", "Ngozi", "Chidi", "Oluwaseun", "Siobhán", "Siobhan", "Niamh",
    "Seán", "Sean", "Bartholomew", "Bob", "bob", "BOB", "Al", "Aaliyah", "Zuzanna", "Žofia", "Zofia",
    "Ñandú", "Nandu", "Ömer", "Omer", "Ünal", "Unal", "Yusuf", "Kai", "kai", "Lars", "Mats", "Maja", "Maïa",
    "Rūta", "Ruta", "Eero", "Ása", "Hafþór", "Hafthor", "Þóra", "Thora", "Ðana", "Ève", "Eve", "eve",
    "J.R.", "JR", "Mary Jane", "Mary-Jane", "Mary  Jane", "St. John", "Saint John", "1st", "X Æ A-12",
]
LAST_NAMES = [
    "Silva", "da Silva", "Da Silva", "DaSilva", "de la Cruz", "De La Cruz", "dela Cruz", "del Río",
    "Del Rio", "Müller", "Mueller", "Muller", "Müller", "Østergaard", "Ostergaard", "Ångström",
    "Angstrom", "Nguyễn", "Nguyen", "O'Brien", "O’Brien", "OBrien", "O Brien", "van der Berg",
    "Van der Berg", "Van Der Berg", "Vanderberg", "McDonald", "MacDonald", "Mcdonald", "mcdonald",
    "Smith", "smith", "SMITH", "Smith-Jones", "Smith Jones", "Śliwiński", "Sliwinski", "Šimek", "Simek",
    "Sîrbu", "Sirbu", "Öztürk", "Ozturk", "Çelik", "Celik", "Kowalski", "Dvořák", "Dvorak", "Žižek",
    "Zizek", "Gómez", "Gomez", "Peña", "Pena", "Ibáñez", "Ibanez", "Kierkegaard", "Lefèvre", "Lefevre",
    "Lefebvre", "L'Écuyer", "L’Ecuyer", "Saint-Pierre", "St. Pierre", "St Pierre", "Zola", "Æbelø",
    "Aebelo", "Straße", "Strasse", "Weiß", "Weiss", "Weiss-Ölz", "İnce", "Ince", "Işık", "Isik", "山田",
    "田中", "Иванов", "Ivanov", "Παπαδόπουλος", "Papadopoulos", "Ó Briain", "Ní Bhriain", "Ng", "Ó",
    "ab", "Abbott", "abbott", "Zyrtec", "zz", "Aalto", "Ahlström", "Ahlstrom", "Ødegård", "Odegard",
    "Łódzki", "Lodzki", "Ðurić", "Djuric", "Ünlü", "Unlu", "Smith II", "Smith 2nd", "Smith-2", "Ståhl",
    "Stahl", "Garcia", "García", "GARCÍA", "Ruíz", "Ruiz", "Bánh", "Phở", "Pho", "Ł", "L",
]
NAME_DECOR = ["", "", "", "", "", "", "", "", "", "", "", "", "", " Jr.", " jr", ", PhD", " 🙂", " (she/her)",
              " (they/them)", " III", " Jr.", " -", ""]
LOCALES = ["en-US", "en-GB", "pt-BR", "pt-PT", "de-DE", "de-CH", "fr-FR", "fr-CA", "es-ES", "es-MX", "sv-SE",
           "da-DK", "nb-NO", "fi-FI", "pl-PL", "cs-CZ", "tr-TR", "ja-JP", "zh-CN", "ru-RU", "el-GR", "ar-EG",
           "he-IL", "hi-IN", "vi-VN", "is-IS", "ga-IE", "lt-LT", "hr-HR"]
EMAIL_DOMAINS = ["example.com", "Example.COM", "mail.example.org", "exämple.de", "beispiel.de", "exemple.fr",
                 "ejemplo.es", "例え.jp", "пример.рф", "post.example.se", "Example.co.uk", "test.example.net"]
USER_STATUS = ["active"] * 88 + ["pending"] * 5 + ["suspended"] * 4 + ["deleted"] * 3
VEHICLES = ["bicycle", "e-bike", "scooter", "motorbike", "car", "Car", "on foot", "cargo bike", "van"]

MERCHANT_BASES = [
    "Café Rouge", "Cafe Rouge", "café rouge", "Bäckerei Müller", "Baeckerei Mueller", "Ølbaren", "Olbaren",
    "Zoë's Kitchen", "Zoe's Kitchen", "Zoë’s Kitchen", "Ząbkowice Deli", "The Noodle Bar", "noodle bar",
    "Noodle-Bar", "Ünlü Kebap", "Unlu Kebap", "Łódź Pierogarnia", "Lodz Pierogarnia", "東京ラーメン",
    "Tokyo Ramen", "Ресторан Пушкин", "Restoran Pushkin", "Ταβέρνα Ηλίας", "Taverna Ilias", "Smörgås Chef",
    "Smorgas Chef", "Crème de la Crème", "Creme de la Creme", "Pão & Cia", "Pao & Cia", "Phở Hòa", "Pho Hoa",
    "Bánh Mì Saigon", "Banh Mi Saigon", "Straßencafé", "Strassencafe", "Æblehaven", "Aeblehaven", "Ölstube",
    "St. Louis BBQ", "Saint Louis BBQ", "St Louis BBQ", "O'Malley's", "O’Malley’s", "OMalleys", "7-Eleven",
    "7 Eleven", "Seven Eleven", "24/7 Market", "a.b.c. Grocers", "ABC Grocers", "abc grocers", "Zz Top Pizza",
    "Aardvark Supplies", "İstanbul Döner", "Istanbul Doner", "Isık Pide", "La Niña", "La Nina", "El Niño",
    "Ñam Ñam", "Nam Nam", "Ça Va", "Ca Va", "Hôtel du Nord", "Hotel du Nord", "Mañana Tacos", "Manana Tacos",
    "Ristorante Tre Sorelle", "Dvořák Bistro", "Dvorak Bistro", "Kaffe Øst", "Kaffe Ost", "مطعم الشام",
    "Matam al-Sham", "בית קפה", "Beit Cafe", "शुद्ध भोजन", "Shuddh Bhojan", "Fish & Chips", "Fish and Chips",
    "Fish'n'Chips", "Nordic Øl & Mad", "Grüne Küche", "Gruene Kueche", "Green Kitchen", "Ögon Optik",
]
MERCHANT_SUFFIX = ["", "", "", "", " #2", " #10", " — Downtown", " - Downtown", " (Old Town)", " Express",
                   " express", " GmbH", " AB", " S.A.", " Ltd.", " 2.0", " ☕", " & Sons", " and Sons"]
CATEGORIES = ["grocery", "restaurant", "bakery", "pharmacy", "convenience", "café", "cafe", "florist",
              "liquor", "pet supplies", "electronics", "Électronique", "Bücher", "books", "hardware"]
STREETS = ["Main St", "Rua Augusta", "Bahnhofstraße", "Bahnhofstrasse", "Øster Allé", "Calle Mayor",
           "ul. Piotrkowska", "Champs-Élysées", "İstiklal Caddesi", "Nevsky Prospekt", "Невский проспект",
           "Karl Johans gate", "Drottninggatan", "Rue de l'Église", "Rue de l’Eglise", "Via Roma",
           "Königsallee", "Koenigsallee", "1st Avenue", "First Avenue", "10th St", "2nd St", "Broadway",
           "Λεωφόρος Αθηνών", "銀座通り", "Strøget", "Stroget", "Avenida Paulista", "Av. Paulista"]

PRODUCT_ADJ = ["Organic", "organic", "Fresh", "fresh", "Smoked", "Crème", "Creme", "Spicy", "Jalapeño",
               "Jalapeno", "Gluten-free", "Gluten free", "Vegan", "vegan", "Artisanal", "Little", "Big",
               "Extra-Large", "Œuvre", "Ærø", "Aero", "Ökologisch", "Oekologisch", "Ψητό", "Свежий", "有机",
               "Deluxe", "deluxe", "Zesty", "Ånglagad", "Ultra", "Mini", "Á la carte", "A la carte", ""]
PRODUCT_NOUN = ["Café Latte", "Cafe Latte", "Latte", "crème brûlée", "Creme Brulee", "Cheese", "Pão de Queijo",
                "Pao de Queijo", "Smörgåsbord", "Smorgasbord", "Bánh Mì", "Banh Mi", "Crêpe", "Crepe",
                "Rösti", "Rosti", "Pierogi", "Phở", "Pho", "Ramen 🍜", "Ramen", "Açaí Bowl", "Acai Bowl",
                "Jalapeño Poppers", "jalapeno poppers", "Bagel", "bagel", "Brötchen", "Broetchen", "Croissant",
                "Kanelbulle", "Kanelbullar", "Sushi", "寿司", "Борщ", "Borscht", "Moussaka", "Μουσακάς",
                "Döner", "Doner", "Baklava", "Paella", "Tortilla", "Smørrebrød", "Smorrebrod", "Gâteau",
                "Gateau", "Straßenpizza", "Strassenpizza", "Œufs", "Oeufs", "Zebra Cake", "apple", "Apple",
                "APPLE", "Äpfel", "Aepfel", "Ice Cream", "Ice-cream", "Icecream", "Toothpaste", "Batteries"]
PRODUCT_SIZE = ["", "", "", " – 12 oz", " - 12 oz", " 500 g", " 500g", " (6-pack)", " 6pk", " x2", " ×2", " 1 L",
                " 1L", " #1", " #10", " #2", " v2", " XL", " xl", " S/M", " ½ kg", " 0.5 kg"]
TAGS = ["vegan", "Vegan", "gluten-free", "spicy", "new", "sale", "organic", "local", "lokal", "økologisk",
        "bio", "Bio", "kids", "family size", "best seller", "limited", "seasonal", "été", "summer", "été 2026",
        "a,b", 'quote"tag', "back\\slash", "{braces}", "NULL", "", " padded "]
SENTENCES = [
    "Arrived quickly and still warm.", "Would order again!", "Not what I expected.",
    "The crème brûlée was perfect — crisp on top.", "Livraison rapide, très bon goût.",
    "Sehr lecker, aber zu teuer.", "Muito bom! Recomendo.", "Smakade utmärkt.", "Bardzo dobre jedzenie.",
    "Çok güzeldi, teşekkürler.", "とても美味しかったです。", "Очень вкусно, спасибо!", "Πολύ νόστιμο.",
    "رائع جدا", "טעים מאוד", "बहुत स्वादिष्ट", "Rất ngon!", "Ótimo atendimento.", "Fantastisk mad 🙂",
    "The driver said \"enjoy\" and left.", "Price was $12.99\\portion, a bit much.", "5/5 ★★★★★",
    "Missing one item.\tRefund requested.", "Line one.\nLine two after a newline.", "ok", "OK", "Ok.",
    "Straße was closed, so the courier walked.", "Zoë loved it; Émile didn't.", "", "   ",
    "Cold.", "Item was ß-shaped, oddly.", "İyi değil.", "N/A", "null", "NULL", "\\N literally",
]
REVIEW_TITLES = ["Great", "great", "GREAT", "Très bien", "Tres bien", "Sehr gut", "Ótimo", "Otimo", "Meh",
                 "meh", "Awful", "Ærligt talt godt", "Aerligt talt godt", "Ölçülü", "Excellent!", "excellent",
                 "Zzz", "A+", "a+", "5 stars", "Five stars", "★★★★★", "😋", None, None, ""]
REVIEW_LANGS = ["en", "fr", "de", "pt", "sv", "pl", "tr", "ja", "ru", "el", "ar", "he", "hi", "vi", "da", None]
PATHS = ["/", "/search?q=cr%C3%A8me%20br%C3%BBl%C3%A9e", "/search?q=pho", "/search?q=ph%E1%BB%9F", "/cart",
         "/checkout", "/account", "/help", "/stores/{}", "/products/{}", "/products/{}/reviews", "/orders/{}"]
REFERRERS = [None, None, "https://www.google.com/", "https://duckduckgo.com/", "https://t.co/xyz",
             "android-app://com.google.android.gm", "https://exämple.de/ünïcode?q=ä", ""]
USER_AGENTS = [
    "Mozilla/5.0 (Macintosh; Intel Mac OS X 14_5) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Safari/605.1.15",
    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0 Safari/537.36",
    "Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 Mobile/15E148",
    "Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 Chrome/126.0 Mobile Safari/537.36",
    "DeliveryApp/4.2.0 (iOS 17.5; iPhone15,2)", "DeliveryApp/4.1.9 (Android 14; SM-S918B)", "curl/8.8.0", None,
]
ORDER_STATUS = (["delivered"] * 78 + ["cancelled"] * 7 + ["refunded"] * 2 + ["en_route"] * 3 + ["ready"] * 2
                + ["preparing"] * 3 + ["accepted"] * 2 + ["pending"] * 3)
PAY_METHODS = ["card", "card", "card", "card", "apple_pay", "google_pay", "paypal", "pix", "klarna", "cash",
               "gift_card", "Card"]
COUPONS = [None] * 30 + ["SAVE10", "save10", "Save10", "ÉTÉ2026", "été2026", "Ete2026", "straße", "STRASSE",
                         "İNDİRİM", "indirim", "WELCOME", "welcome", "ÇAY5", "çay5", "free-ship", "FREE_SHIP"]
CURRENCIES = {"US": "USD", "BR": "BRL", "PT": "EUR", "DE": "EUR", "CH": "CHF", "FR": "EUR", "ES": "EUR",
              "SE": "SEK", "DK": "DKK", "NO": "NOK", "FI": "EUR", "PL": "PLN", "CZ": "CZK", "TR": "TRY",
              "JP": "JPY", "CN": "CNY", "RU": "RUB", "GR": "EUR", "EG": "EGP", "IL": "ILS", "IN": "INR",
              "VN": "VND", "IS": "ISK", "IE": "EUR", "GB": "GBP", "CA": "CAD", "MX": "MXN", "NL": "EUR",
              "IT": "EUR", "AT": "EUR", "LT": "EUR", "HR": "EUR", "AR": "ARS", "CO": "COP", "KR": "KRW",
              "NG": "NGN", "KE": "KES", "AU": "AUD", "PE": "PEN"}
AUDIT_ACTIONS = ["order.placed", "order.accepted", "order.cancelled", "payment.captured", "payment.failed",
                 "delivery.assigned", "delivery.completed", "user.login", "user.updated", "store.closed",
                 "inventory.adjusted", "coupon.applied"]

# Regions: (code, name, country, timezone, lon, lat, alternative spellings for
# store.city, postal code pattern). The alternatives make equality lookups by
# city differ in interesting ways ("Sao Paulo" vs "São Paulo").
REGIONS = [
    ("lis", "Lisboa", "PT", "Europe/Lisbon", -9.139, 38.722, ["Lisboa", "Lisbon", "lisboa"], "{d4}-{d3}"),
    ("sao", "São Paulo", "BR", "America/Sao_Paulo", -46.633, -23.550, ["São Paulo", "Sao Paulo", "SÃO PAULO", "São Paulo"], "{d5}-{d3}"),
    ("zrh", "Zürich", "CH", "Europe/Zurich", 8.541, 47.376, ["Zürich", "Zurich", "Zuerich"], "{d4}"),
    ("cgn", "Köln", "DE", "Europe/Berlin", 6.960, 50.937, ["Köln", "Koeln", "Cologne", "Koln"], "{d5}"),
    ("muc", "München", "DE", "Europe/Berlin", 11.576, 48.137, ["München", "Muenchen", "Munich"], "{d5}"),
    ("ber", "Berlin", "DE", "Europe/Berlin", 13.405, 52.520, ["Berlin", "berlin", "BERLIN"], "{d5}"),
    ("par", "Paris", "FR", "Europe/Paris", 2.352, 48.856, ["Paris", "paris"], "{d5}"),
    ("mrs", "Marseille", "FR", "Europe/Paris", 5.369, 43.296, ["Marseille", "Marseilles"], "{d5}"),
    ("mtl", "Montréal", "CA", "America/Toronto", -73.567, 45.501, ["Montréal", "Montreal", "montréal"], "{A}{d1}{A} {d1}{A}{d1}"),
    ("mad", "Madrid", "ES", "Europe/Madrid", -3.703, 40.416, ["Madrid"], "{d5}"),
    ("svq", "Sevilla", "ES", "Europe/Madrid", -5.984, 37.389, ["Sevilla", "Seville"], "{d5}"),
    ("sto", "Stockholm", "SE", "Europe/Stockholm", 18.068, 59.329, ["Stockholm"], "{d3} {d2}"),
    ("mmx", "Malmö", "SE", "Europe/Stockholm", 13.003, 55.604, ["Malmö", "Malmo"], "{d3} {d2}"),
    ("cph", "København", "DK", "Europe/Copenhagen", 12.568, 55.676, ["København", "Copenhagen", "Kobenhavn"], "{d4}"),
    ("aes", "Ålesund", "NO", "Europe/Oslo", 6.149, 62.472, ["Ålesund", "Aalesund", "Alesund"], "{d4}"),
    ("osl", "Oslo", "NO", "Europe/Oslo", 10.752, 59.913, ["Oslo"], "{d4}"),
    ("hel", "Helsinki", "FI", "Europe/Helsinki", 24.938, 60.169, ["Helsinki", "Helsingfors"], "{d5}"),
    ("krk", "Kraków", "PL", "Europe/Warsaw", 19.945, 50.064, ["Kraków", "Krakow", "Cracow"], "{d2}-{d3}"),
    ("lcj", "Łódź", "PL", "Europe/Warsaw", 19.456, 51.759, ["Łódź", "Lodz", "Łódź"], "{d2}-{d3}"),
    ("prg", "Praha", "CZ", "Europe/Prague", 14.437, 50.075, ["Praha", "Prague"], "{d3} {d2}"),
    ("ist", "İstanbul", "TR", "Europe/Istanbul", 28.978, 41.008, ["İstanbul", "Istanbul", "istanbul", "ıstanbul"], "{d5}"),
    ("izm", "İzmir", "TR", "Europe/Istanbul", 27.142, 38.423, ["İzmir", "Izmir"], "{d5}"),
    ("tyo", "東京", "JP", "Asia/Tokyo", 139.692, 35.689, ["東京", "Tokyo", "Tōkyō", "Toukyou"], "{d3}-{d4}"),
    ("osa", "Ōsaka", "JP", "Asia/Tokyo", 135.502, 34.694, ["Ōsaka", "Osaka", "大阪"], "{d3}-{d4}"),
    ("sha", "上海", "CN", "Asia/Shanghai", 121.474, 31.230, ["上海", "Shanghai"], "{d6}"),
    ("mow", "Москва", "RU", "Europe/Moscow", 37.618, 55.756, ["Москва", "Moskva", "Moscow"], "{d6}"),
    ("ath", "Αθήνα", "GR", "Europe/Athens", 23.728, 37.984, ["Αθήνα", "Athina", "Athens"], "{d3} {d2}"),
    ("cai", "القاهرة", "EG", "Africa/Cairo", 31.236, 30.044, ["القاهرة", "Cairo", "al-Qahira"], "{d5}"),
    ("tlv", "תל אביב", "IL", "Asia/Jerusalem", 34.782, 32.085, ["תל אביב", "Tel Aviv", "Tel-Aviv"], "{d7}"),
    ("del", "दिल्ली", "IN", "Asia/Kolkata", 77.209, 28.614, ["दिल्ली", "Delhi", "New Delhi"], "{d6}"),
    ("sgn", "Hồ Chí Minh", "VN", "Asia/Ho_Chi_Minh", 106.630, 10.823, ["Hồ Chí Minh", "Ho Chi Minh City", "Sài Gòn", "Saigon"], "{d6}"),
    ("rey", "Reykjavík", "IS", "Atlantic/Reykjavik", -21.942, 64.146, ["Reykjavík", "Reykjavik"], "{d3}"),
    ("dub", "Baile Átha Cliath", "IE", "Europe/Dublin", -6.260, 53.350, ["Dublin", "Baile Átha Cliath"], "D{d2} {A}{d1}{A}{d1}"),
    ("lon", "London", "GB", "Europe/London", -0.128, 51.507, ["London", "london", "LONDON"], "{A}{A}{d1} {d1}{A}{A}"),
    ("nyc", "New York", "US", "America/New_York", -74.006, 40.713, ["New York", "New York City", "NYC", "new york"], "{d5}"),
    ("sfo", "San Francisco", "US", "America/Los_Angeles", -122.419, 37.775, ["San Francisco", "SF", "san francisco"], "{d5}"),
    ("ams", "Amsterdam", "NL", "Europe/Amsterdam", 4.904, 52.367, ["Amsterdam", "'s-Hertogenbosch"], "{d4} {A}{A}"),
    ("rom", "Roma", "IT", "Europe/Rome", 12.496, 41.903, ["Roma", "Rome"], "{d5}"),
    ("vie", "Wien", "AT", "Europe/Vienna", 16.373, 48.208, ["Wien", "Vienna"], "{d4}"),
    ("vno", "Vilnius", "LT", "Europe/Vilnius", 25.279, 54.687, ["Vilnius"], "LT-{d5}"),
    ("zag", "Zagreb", "HR", "Europe/Zagreb", 15.982, 45.815, ["Zagreb"], "{d5}"),
    ("bue", "Buenos Aires", "AR", "America/Argentina/Buenos_Aires", -58.382, -34.604, ["Buenos Aires", "CABA"], "{A}{d4}{A}{A}{A}"),
    ("bog", "Bogotá", "CO", "America/Bogota", -74.072, 4.711, ["Bogotá", "Bogota"], "{d6}"),
    ("cdmx", "Ciudad de México", "MX", "America/Mexico_City", -99.133, 19.433, ["Ciudad de México", "Mexico City", "CDMX"], "{d5}"),
    ("sel", "서울", "KR", "Asia/Seoul", 126.978, 37.567, ["서울", "Seoul"], "{d5}"),
    ("los", "Lagos", "NG", "Africa/Lagos", 3.379, 6.524, ["Lagos"], "{d6}"),
    ("nbo", "Nairobi", "KE", "Africa/Nairobi", 36.822, -1.292, ["Nairobi"], "{d5}"),
    ("syd", "Sydney", "AU", "Australia/Sydney", 151.209, -33.869, ["Sydney"], "{d4}"),
    ("lim", "Lima", "PE", "America/Lima", -77.043, -12.046, ["Lima"], "{d5}"),
]
REGION_RADIUS_DEG = 0.18  # about 20 km of latitude


def postal(pattern: str, x: int) -> str:
    """Fill a postal pattern from a hash: {dN} = N digits, {A} = a letter."""
    out, i = [], 0
    while i < len(pattern):
        c = pattern[i]
        if c == "{":
            j = pattern.index("}", i)
            tok = pattern[i + 1:j]
            x = h64(x)
            if tok == "A":
                out.append("ABCDEFGHJKLMNPRSTUVWXYZ"[x % 23])
            else:
                n = int(tok[1:])
                out.append(str(x % (10 ** n)).zfill(n))
            i = j + 1
        else:
            out.append(c)
            i += 1
    return "".join(out)


# Pre-escaped pools used by the generators.
E_FIRST = [esc(s) for s in FIRST_NAMES]
E_LAST = [esc(s) for s in LAST_NAMES]
E_DECOR = [esc(s) for s in NAME_DECOR]
FOLD_FIRST = [fold(s).lower() or "user" for s in FIRST_NAMES]
FOLD_LAST = [fold(s).lower() or "x" for s in LAST_NAMES]
E_LOCALES = [esc(s) for s in LOCALES]
E_DOMAINS = [esc(s) for s in EMAIL_DOMAINS]
E_MERCHANT = [esc(s) for s in MERCHANT_BASES]
E_MSUFFIX = [esc(s) for s in MERCHANT_SUFFIX]
E_CATEGORIES = [esc(s) for s in CATEGORIES]
E_STREETS = [esc(s) for s in STREETS]
E_PADJ = [esc(s) for s in PRODUCT_ADJ]
E_PNOUN = [esc(s) for s in PRODUCT_NOUN]
E_PSIZE = [esc(s) for s in PRODUCT_SIZE]
E_SENT = [esc(s) for s in SENTENCES]
E_RTITLE = [esc(s) for s in REVIEW_TITLES]
E_RLANG = [esc(s) for s in REVIEW_LANGS]
E_REFERRERS = [esc(s) for s in REFERRERS]
E_UA = [esc(s) for s in USER_AGENTS]
E_COUPONS = [esc(s) for s in COUPONS]
E_VEHICLES = [esc(s) for s in VEHICLES]
E_CITY = [[esc(c) for c in r[6]] for r in REGIONS]
TAG_LITS = [_aq(t) for t in TAGS]  # escaped for COPY when the array is built

# hstore key groups: one pair per group at most, so keys never repeat in a value.
HSTORE_GROUPS: dict[str, list[list[str]]] = {
    "user": [
        [hstore_pair("tier", v) for v in ("gold", "silver", "bronze", "Gold", "platinum")],
        [hstore_pair("language", v) for v in ("en", "fr", "de", "pt-BR", "sv", "tr", "ja")],
        [hstore_pair("newsletter", v) for v in ("yes", "no", "Yes", None)],
        [hstore_pair("theme", v) for v in ("dark", "light", "system")],
        [hstore_pair("dietary", v) for v in ("vegan", "halal", "kosher", "gluten-free", "none", "végétarien")],
        [hstore_pair("Straße", v) for v in ("Hauptstraße 1", "Bahnhofstrasse 22", "")],
        [hstore_pair("preferred name", v) for v in ("Zoë", "Maria, M.", 'J. "Jay"', "李")],
        [hstore_pair("referrer", v) for v in (None, "friend", "ad:google", "")],
        [hstore_pair("note", v) for v in ('has "quotes" and => arrows', "back\\slash", "tab\there", "new\nline", "comma, here")],
        [hstore_pair("", "empty key")],
        [hstore_pair("emoji🙂", v) for v in ("🙂", "🍜", "★")],
        [hstore_pair("ключ", v) for v in ("значение", "Значение")],
    ],
    "merchant": [
        [hstore_pair("tier", v) for v in ("gold", "silver", "bronze")],
        [hstore_pair("cuisine", v) for v in ("thai", "Thaï", "italian", "japanese", "mexican", "nordic", "turkish")],
        [hstore_pair("delivery", v) for v in ("own", "platform", "both")],
        [hstore_pair("vat_registered", v) for v in ("true", "false", None)],
        [hstore_pair("opening_year", str(y)) for y in range(1950, 2026, 5)],
        [hstore_pair("owner name", v) for v in ("Zoë Müller", "Ølaf", "O'Brien", "李娜")],
    ],
    "store": [
        [hstore_pair("parking", v) for v in ("yes", "no", "street")],
        [hstore_pair("wheelchair", v) for v in ("yes", "limited", "no")],
        [hstore_pair("pickup", v) for v in ("true", "false")],
        [hstore_pair("floor", v) for v in ("0", "1", "-1", "M")],
        [hstore_pair("manager", v) for v in ("Søren", "Ines", "Chen", None)],
    ],
    "hours": [
        [hstore_pair("mon", v) for v in ("08:00-22:00", "09:00-17:00", "closed")],
        [hstore_pair("sat", v) for v in ("10:00-23:00", "closed", "24h")],
        [hstore_pair("sun", v) for v in ("closed", "11:00-20:00", None)],
    ],
    "product": [
        [hstore_pair("color", v) for v in ("red", "Red", "rot", "rouge", "röd", "vermelho", "赤")],
        [hstore_pair("size", v) for v in ("S", "M", "L", "XL", "500g", "1L")],
        [hstore_pair("origin", v) for v in ("PT", "BR", "DE", "JP", "local", "Ísland")],
        [hstore_pair("allergens", v) for v in ("nuts", "gluten,milk", "none", "")],
        [hstore_pair("organic", v) for v in ("true", "false")],
        [hstore_pair("brand", v) for v in ("Nestlé", "Nestle", "Ölz", "Arla", "Müller", "Danone")],
        [hstore_pair("weird key\"quote", v) for v in ("x", "=>")],
    ],
    "order": [
        [hstore_pair("channel", v) for v in ("ios", "android", "web", "Web", "api")],
        [hstore_pair("promo", v) for v in ("SAVE10", "été2026", None)],
        [hstore_pair("gift", v) for v in ("true", "false")],
        [hstore_pair("instructions", v) for v in ("Leave at door", "Ring twice", "Não tocar", "Klingeln!", "")],
        [hstore_pair("experiment", v) for v in ("A", "B", "control")],
    ],
    "options": [
        [hstore_pair("spice", v) for v in ("mild", "medium", "hot", "🔥🔥🔥")],
        [hstore_pair("extra", v) for v in ("cheese", "fromage", "Käse", "none")],
        [hstore_pair("note", v) for v in ("no onions", "sans oignons", "ohne Zwiebeln", "")],
    ],
    "payment": [
        [hstore_pair("brand", v) for v in ("visa", "mastercard", "amex", "elo", "Visa")],
        [hstore_pair("last4", f"{n:04d}") for n in (4242, 1111, 5555, 9999, 1)],
        [hstore_pair("3ds", v) for v in ("passed", "failed", "skipped")],
        [hstore_pair("country", v) for v in ("PT", "BR", "US", "DE")],
    ],
    "courier": [
        [hstore_pair("languages", v) for v in ("en", "en,pt", "de,tr", "fr")],
        [hstore_pair("insulated_bag", v) for v in ("true", "false")],
        [hstore_pair("rating", v) for v in ("4.9", "4.5", "3.8")],
    ],
    "proof": [
        [hstore_pair("photo", v) for v in ("s3://proof/abc.jpg", "none")],
        [hstore_pair("signed_by", v) for v in ("Zoë", "neighbour", "Nachbar", None)],
        [hstore_pair("left_at", v) for v in ("door", "reception", "portaria")],
    ],
    "page": [
        [hstore_pair("utm_source", v) for v in ("google", "newsletter", "tiktok")],
        [hstore_pair("ab", v) for v in ("A", "B")],
        [hstore_pair("q", v) for v in ("crème brûlée", "pho", "phở", "PHO")],
    ],
    "audit": [
        [hstore_pair("ip", v) for v in ("10.0.0.1", "2001:db8::1")],
        [hstore_pair("reason", v) for v in ("customer request", "fraud check", "timeout", "", None)],
        [hstore_pair("old", v) for v in ("pending", "accepted")],
        [hstore_pair("new", v) for v in ("accepted", "cancelled")],
    ],
}


def hstore(rnd_random, kind: str, max_pairs: int = 4, null_rate: float = 0.08) -> str:
    """A random hstore value (or NULL) from a kind's key groups."""
    r = rnd_random()
    if r < null_rate:
        return NULL
    groups = HSTORE_GROUPS[kind]
    n = int(rnd_random() * (max_pairs + 1))
    if n == 0:
        return ""
    pairs = []
    ng = len(groups)
    start = int(rnd_random() * ng)
    step = 1 + int(rnd_random() * (ng - 1)) if ng > 1 else 1
    seen = set()
    for i in range(n):
        gi = (start + i * step) % ng
        if gi in seen:
            break
        seen.add(gi)
        g = groups[gi]
        pairs.append(g[int(rnd_random() * len(g))])
    return ", ".join(pairs)


def base36(n: int) -> str:
    digits = "0123456789abcdefghijklmnopqrstuvwxyz"
    if n == 0:
        return "0"
    out = []
    while n:
        n, r = divmod(n, 36)
        out.append(digits[r])
    return "".join(reversed(out))
