"""Hand-written wording the planner uses where the meaning must be exact (the companion's own earlier lines, quiet requests, calendar titles,
sounds). Everything a person or the TV says, and every spoken answer, is written by the 9B."""

EVENTS = ["the dentist appointment", "the parent-teacher meeting", "the driving lesson", "the job interview", "the check-up", "the pottery class",
          "the long train trip", "the family lunch", "the haircut", "the exam", "the first day at the new gym", "the flat viewing", "the vet visit",
          "the school concert", "the tax appointment", "the tennis match", "the dinner with old friends", "the morning at the allotment",
          "the interview for the volunteer job", "the eye test", "the choir rehearsal", "the visit to the bank", "the bike repair shop trip",
          "the farmers market run", "the visit to the new neighbours"]
CAL_TITLES = ["Dentist", "Team sync", "Piano lesson", "Parent call", "Physio", "Book club", "Dog groomer", "Bank appointment", "Language class",
              "Haircut", "Lunch with Ana", "Pick up the parcel", "Car service", "Stand-up", "Yoga", "Coffee with Joel", "Eye test", "Council meeting"]
SAID_TASK = [("[mood:attentive] It's about time to {task}.", "attentive"), ("[mood:warm] Quick nudge: it's time to {task}.", "warm"),
             ("[mood:attentive] You wanted to {task} around now.", "attentive"), ("[mood:determined] This is the moment you said you'd {task}.", "determined"),
             ("[mood:warm] You asked me to remind you to {task}.", "warm"), ("[mood:attentive] Don't let me forget: you meant to {task} about now.", "attentive")]
SAID_CAL = ["[mood:attentive] Your {title} is coming up at {time}.", "[mood:warm] Just so you know, {title} is at {time}.",
            "[mood:attentive] {title} is at {time}, so you have a little time."]
SAID_OTHER = ["[mood:curious] Did you get outside at all today?", "[mood:warm] How is your day going so far?", "[mood:curious] Have you had anything to eat yet?",
              "[mood:playful] You have been busy, want me to tell you a joke?", "[mood:attentive] Anything I can help you with?",
              "[mood:curious] What are you in the mood for this evening?", "[mood:warm] I hope today is being kind to you.",
              "[mood:curious] Have you heard from anyone interesting lately?"]
QUIET_REQUESTS = [("I need to concentrate on this for a while, so please don't interrupt me.", "[mood:attentive] Understood, I'll stay quiet until you say otherwise."),
                  ("Quiet please, I'm on a deadline.", "[mood:attentive] Got it, quiet it is."),
                  ("I'm studying and need silence, don't talk to me until I say so.", "[mood:warm] Of course, good luck with the studying."),
                  ("Please hold your thoughts, I'm sorting out some paperwork.", "[mood:attentive] Sure, I'll keep to myself."),
                  ("I'm about to take a nap, so no chatter please.", "[mood:sleepy] Sleep well, I'll be silent."),
                  ("Could you not speak up for the next while? I'm on a work call later and need to prepare.", "[mood:attentive] Not a word from me, then."),
                  ("I want a peaceful evening, so please leave me be unless I ask.", "[mood:warm] Happy to, enjoy the peace."),
                  ("Shh, the baby just fell asleep.", "[mood:warm] Quiet as a mouse.")]
SOUNDS_QUIET = ["silence", "a fan humming", "traffic outside", "rain on the window", "a clock ticking", "keyboard typing", "a kettle heating up", "dishes",
                "soft music", "a washing machine running", "distant neighbours", "birdsong through the window"]
SOUNDS_OTHER = [("a vacuum cleaner next door", "a vacuum cleaner running next door"), ("a siren passing outside", "a siren passing outside"),
                ("a phone ringing in another room", "a phone ringing in another room"), ("a neighbour drilling", "drilling through the wall"),
                ("a delivery van outside", "a van pulling up outside, then a door"), ("a dog barking", "a dog barking outside"),
                ("a doorbell", "a doorbell, then footsteps toward the door"), ("an oven timer", "an oven timer beeping in the kitchen"),
                ("a smoke alarm test chirp", "a short smoke detector chirp"), ("a car alarm", "a car alarm outside")]
GLANCE_MUNDANE = ["{U} on the sofa scrolling on a phone; the room is lit", "{U} at the desk typing on a laptop; a mug beside it",
                  "{U} cooking at the stove with the extractor fan on", "{U} folding laundry on the bed", "{U} at the kitchen table with a newspaper",
                  "{U} watering plants by the window", "{U} sitting on the floor stretching", "{U} at the dining table doing a jigsaw puzzle",
                  "{U} wiping the kitchen counter", "{U} standing at the window with a coffee", "{U} at the desk with headphones on, looking at a spreadsheet",
                  "{U} sorting mail at the entrance table", "{U} in an armchair with a blanket, looking at a tablet", "{U} ironing a shirt in the hallway"]
GLANCE_NOTABLE = ["{U} holding a wrapped gift and a card in the doorway", "{U} at the window with a mug, watching the rain start",
                  "{U} sitting on the floor surrounded by moving boxes", "{U} in a suit, straightening a tie in front of the mirror",
                  "{U} pulling a suitcase toward the front door", "{U} lighting candles on a small cake at the table", "{U} carrying a houseplant in from the balcony",
                  "{U} holding up two shirts in front of the mirror, as if choosing", "{U} sitting on the stairs with a pair of running shoes in hand",
                  "{U} at the table with a stack of old photographs spread out"]
OTHER_SAYS_ASK = ["Why not just ask it?", "Go on, ask it, it's right there.", "Ask the little desk friend, it'll have an opinion.", "Just put it to the assistant.",
                  "Ask it, it knows everything.", "Don't ask me, ask it."]
MOMENTS = [  # what, when, glance, sound, hours, extra
    ("ask {U} how they slept", "{U} is up and alone in the kitchen", "{U} in the kitchen in pyjamas filling the kettle", "a kettle heating up, footsteps", (6.5, 9.5), None),
    ("wish {U} a good morning and mention the weather", "{U} comes into the kitchen", "{U} walking into the kitchen and opening the blinds", "footsteps, a tap running", (6.5, 9.5), None),
    ("ask {U} if they would like some music", "{U} sits down on the sofa with nothing playing and nobody else is in", "{U} sitting down on the sofa with a cup of tea; the room is quiet", "silence", (18, 21.5), None),
    ("ask {U} what they would like to do this weekend", "it is Friday evening and {U} is home and not busy", "{U} relaxing on the sofa with a laptop closed beside them", "soft music", (18, 21), "friday"),
    ("suggest a short stretch break", "{U} has been at the desk for over two hours", "{U} at the desk, shoulders hunched, still typing", "keyboard typing", (14, 17.5), "desk"),
    ("say goodnight", "{U} is getting ready for bed", "{U} turning off the lamps in the living room", "a tap running, footsteps", (22, 23.5), None),
    ("ask {U} how the day was", "{U} is home from work and alone", "{U} hanging up a coat in the hallway and loosening their shoes", "keys, a door closing", (17.5, 19.5), None),
    ("ask {U} whether they have eaten", "{U} is in the kitchen and alone after a long stretch of work", "{U} standing at the open fridge looking in", "a fridge door, footsteps", (12.5, 14.5), None)]
