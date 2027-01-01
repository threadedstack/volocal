"""Fixed pools the planner draws from: who the users are, where they live, and the wording of the senses. Free text (what people say, what
the camera sees, memories) comes from the 9B, never from here."""
import datetime as dt, math

MOODS = ("neutral attentive thinking curious happy joyful excited warm love relieved proud playful silly mischievous smug surprised amazed "
         "sad disappointed lonely angry annoyed frustrated scared anxious confused skeptical determined embarrassed shy sleepy tired bored").split()

NAMES = ("Maya Tomas Priya Oliver Keiko Rafael Hannah Samir Louise Diego Amara Felix Nadia Jonas Imani Theo Sofia Callum Yara Marcus "
         "Elena Kofi Greta Hiro Ines Bastian Leila Owen Mirela Santiago Aisha Patrick Noor Gabriel Freya Dmitri Chiara Tariq Ruth Anders "
         "Zainab Callie Mateo Odette Rohan Beatrix Jamal Siri Walter Anneke Lucas Farah Nikolai Tessa Emeka Colette Idris Joanna Pablo "
         "Wren Kwame Linnea Arjun Bridget Yusuf Marit Dennis Esme Haruto Corinne Vikram Alma").split()

# (zone id, city, weather unit, southern hemisphere)
ZONES = [("America/Chicago", "Chicago", "F", False), ("America/New_York", "Boston", "F", False), ("America/Los_Angeles", "Portland", "F", False),
         ("America/Denver", "Denver", "F", False), ("Europe/London", "Leeds", "C", False), ("Europe/Berlin", "Hamburg", "C", False),
         ("Europe/Madrid", "Valencia", "C", False), ("Asia/Tokyo", "Osaka", "C", False), ("Asia/Kolkata", "Pune", "C", False),
         ("Australia/Sydney", "Sydney", "C", True), ("Pacific/Auckland", "Wellington", "C", True), ("America/Sao_Paulo", "Curitiba", "C", True),
         ("Europe/Stockholm", "Gothenburg", "C", False), ("Africa/Lagos", "Lagos", "C", False), ("America/Toronto", "Ottawa", "C", False),
         ("Asia/Singapore", "Singapore", "C", False)]

HOMES = ["a third-floor flat", "a small house with a garden", "a studio apartment", "a shared house with two flatmates", "a terraced house",
         "a loft apartment", "a ground-floor flat", "a farmhouse", "a dorm room", "a two-bedroom apartment", "a bungalow", "a houseboat"]
JOBS = ["a nurse on rotating shifts", "a freelance illustrator", "a high-school teacher", "a retired bus driver", "a software tester",
        "a line cook", "a graduate student in chemistry", "a bookkeeper working from home", "a physiotherapist", "a carpenter",
        "a night-shift warehouse worker", "a translator", "a stay-at-home parent of two", "a primary-school teacher", "a wedding photographer",
        "a pharmacist", "a retired librarian", "an electrician", "a data analyst", "a florist", "a nursing student", "a taxi driver",
        "a bakery owner", "a postdoc in linguistics", "a call-centre supervisor", "a landscaper", "a veterinary assistant", "a journalist",
        "a part-time barista and painter", "an accountant", "a retired farmer", "a pilates instructor", "a game designer", "a paramedic"]
HOUSEHOLDS = ["lives alone", "lives with a partner", "lives with two flatmates", "lives with a partner and a toddler", "lives with their elderly mother",
              "lives with a dog", "lives with a teenager", "shares the place with a brother", "lives alone with two cats"]
NICKS = ["Pip", "Juno", "Bean", "Ziggy", "Tilly", "Odie", "Moss", "Pico", "Nova", "Biscuit", "Sprout", "Clover"]


def sunset_minutes(date, south):
    doy = date.timetuple().tm_yday
    s = math.sin(2 * math.pi * (doy - 80) / 365)
    return int(18 * 60 + 15 + (-150 if south else 150) * s)


def clock12(minutes):
    h, m = divmod(int(minutes) % 1440, 60)
    return "%d:%02d %s" % (h % 12 or 12, m, "am" if h < 12 else "pm")


def clock_of(t):
    return clock12(t.hour * 60 + t.minute)


def weekday(d):
    return ["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday"][d.weekday()]


def when_clock(t):
    """`Friday 2027-01-01 around 9:00 am`: a clock time with its date, as a reflection writes it."""
    return "%s %s around %s" % (weekday(t), t.strftime("%Y-%m-%d"), clock_of(t))


def fmt(t):
    return t.strftime("%Y-%m-%d %H:%M")
