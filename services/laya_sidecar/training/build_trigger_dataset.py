"""Build the synthetic Rioplatense training CSV for reactive-trigger matching (#524, S1).

Every message below was written for this file: none comes from a real patient, and none
is copied from the evaluation sets (`data/trigger_eval_extended.json` and the #449 fixture).
`check_no_overlap` enforces that, and the topics marked held-out in the extended eval set
never appear here, so the evaluation also measures conditions the model has never seen.

Output columns: message, condition, label (1 = the message meets the condition), kind
(positive | cross_topic | near_miss | neutral | multi).

Usage:
    python -m services.laya_sidecar.training.build_trigger_dataset \
        --out services/laya_sidecar/data/trigger_train.csv
"""
import argparse
import csv
import json
import random
import unicodedata
from pathlib import Path

DATA_DIR = Path(__file__).resolve().parent.parent / "data"
EVAL_PATH = DATA_DIR / "trigger_eval_extended.json"

# topic -> conditions (paraphrases a professional might write), positives, near misses.
TOPICS = {
    "madre": {
        "conditions": [
            "Habla de una pelea o discusión con su mamá",
            "Conflicto reciente con la madre",
            "Menciona tensión en el vínculo con su madre",
            "Relata que discutió con su madre",
        ],
        "positive": [
            "Mi mamá me llamó para reprocharme que no voy a visitarla y le corté el teléfono.",
            "Otra vez discutí con mi madre por cómo crío a mis hijos.",
            "Con mi vieja no nos hablamos desde el sábado, me dijo cosas muy feas.",
            "Mi mamá critica todo lo que hago y hoy exploté y le dije de todo.",
            "Fui a lo de mi madre y terminamos a los gritos por una pavada.",
            "Me peleé con mi vieja porque quiere que vuelva a vivir con ella.",
            "Mi mamá me hizo sentir culpable toda la tarde y terminamos discutiendo.",
            "La discusión con mi madre de anoche me dejó temblando.",
        ],
        "near": [
            "Le llevé flores a mi mamá por su cumpleaños y se puso contenta.",
            "Mi madre me ayudó a pintar el departamento.",
            "Mi tía y mi prima se pelearon en el cumpleaños.",
            "Charlé con mi mamá de recetas, fue una linda tarde.",
        ],
    },
    "pareja": {
        "conditions": [
            "Discusión o conflicto con la pareja",
            "Relata una pelea con su novio, novia, esposo o esposa",
            "Menciona problemas de pareja",
            "Habla de tensiones o peleas en su relación de pareja",
        ],
        "positive": [
            "Mi novio y yo nos peleamos porque nunca tiene tiempo para mí.",
            "Con mi esposa discutimos toda la noche por la plata de las vacaciones.",
            "Ayer tuve una pelea horrible con Lucas y se fue a dormir al sillón.",
            "Mi pareja me dijo que quiere un tiempo y quedamos muy mal.",
            "Discutimos con mi novia porque se olvidó de nuestro aniversario.",
            "Mi marido me gritó delante de los chicos y no le hablo.",
            "Con mi pareja estamos todo el tiempo peleando por cualquier cosa.",
            "Tuvimos una discusión fuerte con mi compañero por la mudanza.",
        ],
        "near": [
            "Mi pareja me sorprendió con una cena y fue hermoso.",
            "Con mi novio estamos planeando irnos de viaje en enero.",
            "Mi hermano se peleó con su novia y me lo contó.",
            "Con mi esposa armamos juntos la biblioteca nueva.",
        ],
    },
    "sueno": {
        "conditions": [
            "Problemas para dormir",
            "Menciona insomnio o mal descanso",
            "Refiere que no puede conciliar el sueño o se despierta de noche",
            "Habla de dificultades con el sueño",
        ],
        "positive": [
            "No puedo dormir hace días, me acuesto y la cabeza no para.",
            "Me desvelé otra vez a las tres de la mañana y ya no me dormí.",
            "Estoy durmiendo cuatro horas por noche, me despierto sobresaltada.",
            "Anoche di vueltas en la cama hasta que amaneció.",
            "Me cuesta horrores dormirme, aunque esté muerta de cansancio.",
            "Me despierto a cada rato durante la noche y no descanso nada.",
            "Pasé otra noche en vela mirando el techo.",
            "Hace un mes que duermo pésimo y me levanto agotado.",
        ],
        "near": [
            "Dormí ocho horas de corrido y me desperté descansado.",
            "Compré un colchón nuevo y está buenísimo.",
            "Mi bebé durmió toda la noche por primera vez.",
            "Me fui a dormir temprano porque al otro día viajaba.",
        ],
    },
    "alcohol": {
        "conditions": [
            "Consumo de alcohol para calmarse",
            "Menciona tomar alcohol en exceso",
            "Refiere haber bebido de más o para aliviar la angustia",
            "Habla de consumo problemático de alcohol",
        ],
        "positive": [
            "Ayer me tomé una botella de vino entera para poder dormir.",
            "Cuando estoy mal me sirvo un fernet tras otro.",
            "El sábado me emborraché tanto que no me acuerdo de nada.",
            "Volví a tomar todas las noches para no pensar.",
            "Me tomé cinco cervezas sola en casa porque estaba angustiada.",
            "Terminé la noche tirado de tanto alcohol.",
            "Para calmar los nervios me tomé unos tragos antes de la reunión.",
            "Estoy tomando más de la cuenta, casi todos los días.",
        ],
        "near": [
            "Tomé un vaso de vino con la cena, como siempre.",
            "Fui a una cata de vinos con amigas y probamos un poquito de cada uno.",
            "Mi primo trabaja en una cervecería artesanal.",
            "Dejé de tomar gaseosa y estoy tomando más agua.",
        ],
    },
    "atracon": {
        "conditions": [
            "Episodio de atracón",
            "Refiere haber comido compulsivamente",
            "Menciona pérdida de control al comer",
            "Habla de comer en exceso sin poder parar",
        ],
        "positive": [
            "Me comí una pizza entera y un alfajor tras otro sin poder frenar.",
            "Volví a darme un atracón a la noche, no podía parar de comer.",
            "Comí hasta sentir que iba a explotar y después me sentí horrible.",
            "Me levanté a la madrugada y me comí todo lo dulce que había.",
            "Arranqué con un pedazo de chocolate y terminé con la tableta entera y más.",
            "Comí compulsivamente toda la tarde mientras estudiaba.",
            "Me atraqué con facturas a escondidas de mi familia.",
            "Perdí el control con la comida otra vez después de la discusión.",
        ],
        "near": [
            "Almorcé una ensalada con pollo y quedé bien.",
            "Fuimos a comer a una parrilla y pedí un bife.",
            "Mi hermana está haciendo dieta para un casamiento.",
            "Hoy cociné guiso para toda la semana.",
        ],
    },
    "panico": {
        "conditions": [
            "Ataque de pánico",
            "Describe síntomas de una crisis de angustia aguda",
            "Refiere haber tenido una crisis de pánico",
            "Menciona taquicardia, falta de aire y miedo intenso de golpe",
        ],
        "positive": [
            "Me dio un ataque de pánico en el tren, sentía que me ahogaba.",
            "De golpe se me aceleró el corazón y creí que me iba a morir.",
            "Tuve una crisis en la fila del banco, me temblaban las manos y no podía respirar.",
            "Sentí que me desmayaba en el shopping y tuve que salir corriendo.",
            "Anoche me despertó un ataque de pánico, me faltaba el aire.",
            "En la reunión me agarró una crisis de angustia, me dolía el pecho.",
            "Me vino el pánico manejando y tuve que parar en la banquina.",
            "Me agarró tanta desesperación en el ascensor que pensé que me volvía loca.",
        ],
        "near": [
            "Me puse un poco nervioso antes de hablar en público, nada grave.",
            "Hice mucho ejercicio y se me aceleró el corazón, normal.",
            "Vi una película de terror y me asusté un poco.",
            "Mi amiga me contó que tiene ataques de pánico.",
        ],
    },
    "abandono": {
        "conditions": [
            "Quiere dejar la terapia",
            "Duda sobre continuar el tratamiento",
            "Expresa que la terapia no le sirve",
            "Menciona interrumpir las sesiones",
        ],
        "positive": [
            "Estoy pensando en no venir más, no le veo sentido a la terapia.",
            "Creo que voy a dejar el tratamiento, no me está ayudando.",
            "Siento que hablar acá no cambia nada, quizás lo dejo.",
            "Me cuesta mucho seguir con las sesiones, tengo ganas de abandonar.",
            "La verdad no sé para qué sigo yendo a terapia.",
            "Estoy por cortar con el tratamiento este mes.",
            "Siento que no avanzo y me dan ganas de dejar todo esto.",
            "Me planteé suspender las sesiones porque no me sirven.",
        ],
        "near": [
            "Quería confirmar el horario de la sesión del jueves.",
            "La última sesión me dejó pensando cosas importantes.",
            "Le recomendé a una amiga que haga terapia.",
            "Llegué tarde a la sesión por el tránsito, perdón.",
        ],
    },
    "trabajo": {
        "conditions": [
            "Conflicto laboral",
            "Problemas con el jefe o compañeros",
            "Relata malestar o tensión en el trabajo con otras personas",
            "Menciona maltrato o discusiones en el trabajo",
        ],
        "positive": [
            "Mi jefa me humilló delante del cliente y me quedé helada.",
            "Un compañero se adjudicó mi trabajo y discutimos fuerte.",
            "En la oficina me ignoran todos desde que me quejé.",
            "El gerente me amenazó con echarme si no me quedaba hasta tarde.",
            "Tuve un cruce feo con mi supervisor por los horarios.",
            "En el laburo hay un compañero que me hace la vida imposible.",
            "Me retaron frente a todo el equipo y me sentí un nene.",
            "Me peleé con la encargada del turno y casi renuncio.",
        ],
        "near": [
            "Me ascendieron en el trabajo y estoy feliz.",
            "Hoy almorcé con los compañeros y nos reímos mucho.",
            "Mi viejo se jubiló después de treinta años.",
            "Arranqué a trabajar desde casa los viernes.",
        ],
    },
    "aislamiento": {
        "conditions": [
            "Aislamiento social",
            "Evita ver a otras personas",
            "Refiere encerrarse o no querer contacto con nadie",
            "Menciona cancelar planes para no ver gente",
        ],
        "positive": [
            "Cancelé la cena con mis amigas, no quiero ver a nadie.",
            "Hace días que no salgo de mi pieza ni atiendo el teléfono.",
            "Me inventé una excusa para no ir al cumpleaños de mi primo.",
            "Prefiero quedarme encerrado, la gente me agota.",
            "Dejé de ir al club porque no me banco estar con otros.",
            "Apagué el celular todo el finde para que nadie me hable.",
            "No fui al casamiento, me quedé solo en casa.",
            "Le dije que no a todos los planes de esta semana.",
        ],
        "near": [
            "Me quedé en casa porque tenía fiebre.",
            "Disfruto mucho de tener un rato a solas para leer.",
            "Mi amiga se fue a vivir afuera y la extraño.",
            "Salí con mis compañeros a tomar algo y la pasé bien.",
        ],
    },
    "ex": {
        "conditions": [
            "Menciona a su ex pareja",
            "Contacto con su ex",
            "Habla de su expareja o de la ruptura",
            "Refiere que se comunicó con su ex o pensó en él o ella",
        ],
        "positive": [
            "Me crucé a mi ex en el súper y me temblaron las piernas.",
            "Mi ex me escribió para pedirme perdón y no sé qué hacer.",
            "Sigo pensando todo el tiempo en mi exnovia.",
            "Llamé a mi ex borracho y le dije que lo extraño.",
            "Mi ex marido no me pasa la cuota y me manda mensajes horribles.",
            "Volví a ver las fotos con mi ex y me puse a llorar.",
            "Me enteré de que mi ex se casa y me derrumbé.",
            "Hablé con mi exesposa para arreglar lo de los chicos y fue tenso.",
        ],
        "near": [
            "Mi amiga volvió con su ex y está contenta.",
            "Me encontré con un exjefe en la calle.",
            "Exporté las fotos del viaje a la computadora.",
            "Fui a la reunión de exalumnos del secundario.",
        ],
    },
    "autocritica": {
        "conditions": [
            "Autocrítica severa",
            "Se insulta o se desvaloriza",
            "Expresa sentirse inútil o un fracaso",
            "Habla de sí con desprecio",
        ],
        "positive": [
            "Soy un inútil, arruino todo lo que toco.",
            "No sirvo para nada, ni para cocinar un huevo.",
            "Siento que soy una fracasada en todo.",
            "Me odio por haber dicho eso, soy un idiota.",
            "Todos pueden y yo no, soy un desastre como persona.",
            "Me la pasé diciéndome que soy una basura.",
            "Nunca voy a lograr nada, soy un perdedor.",
            "Me siento una porquería, no valgo nada.",
        ],
        "near": [
            "Me equivoqué en la receta pero la corregí y quedó rica.",
            "Estoy orgullosa de cómo manejé la reunión.",
            "Mi hermano siempre fue muy exigente consigo mismo.",
            "Hoy aprendí algo nuevo en el curso.",
        ],
    },
    "duelo": {
        "conditions": [
            "Duelo por un ser querido",
            "Menciona a alguien que falleció",
            "Recuerda la muerte de un familiar o amigo",
            "Habla de la pérdida de una persona querida",
        ],
        "positive": [
            "Extraño mucho a mi abuela desde que se murió.",
            "Hoy pasé por la casa de mi tío que falleció y me angustié.",
            "Se cumplen dos años de la muerte de mi mamá.",
            "Soñé con mi amigo que murió en el accidente.",
            "Todavía no puedo aceptar que mi papá ya no esté.",
            "Escuché la canción que le gustaba a mi abuelo fallecido y lloré.",
            "Desde el velorio de mi hermano no puedo concentrarme.",
            "Fui a misa por el aniversario de la muerte de mi madrina.",
        ],
        "near": [
            "Mi abuelo cumplió noventa años y lo festejamos.",
            "Vi una serie sobre un detective que investiga muertes.",
            "Se rompió el auto y tuve que llevarlo al taller.",
            "Visité a mi tía en el hospital, ya le dieron el alta.",
        ],
    },
    "examen": {
        "conditions": [
            "Ansiedad por exámenes",
            "Nervios por rendir una materia",
            "Refiere miedo o angustia ante una evaluación de la facultad o el colegio",
            "Menciona preocupación por un parcial o final",
        ],
        "positive": [
            "Rindo el final el lunes y estoy en pánico, siento que no sé nada.",
            "No puedo estudiar de los nervios que tengo por el parcial.",
            "Me tiembla todo cuando pienso en el examen de ingreso.",
            "Tengo miedo de desaprobar otra vez la materia.",
            "Me quedé en blanco estudiando para el oral de mañana.",
            "La semana de exámenes me tiene con el estómago revuelto.",
            "Estoy aterrada por el recuperatorio del viernes.",
            "Cada vez que pienso en el final de Anatomía me angustio.",
        ],
        "near": [
            "Me fue bien en el parcial, saqué un nueve.",
            "Me inscribí en la facultad para el año que viene.",
            "Mi hija rindió el examen de inglés y aprobó.",
            "Terminé de cursar y me tomo vacaciones.",
        ],
    },
    "ira": {
        "conditions": [
            "Episodio de ira",
            "Descontrol del enojo",
            "Relata haber explotado de bronca",
            "Menciona golpear cosas o gritar por enojo",
        ],
        "positive": [
            "Pateé la puerta de la bronca y le hice un agujero.",
            "Exploté con el del delivery y lo insulté a los gritos.",
            "Me cegué de rabia y tiré el plato contra la pared.",
            "Le toqué bocina y lo insulté a un tipo hasta quedar ronco.",
            "Me agarró una furia que no podía controlar.",
            "Grité tanto en la discusión que los vecinos golpearon.",
            "Rompí una silla de la bronca que tenía.",
            "Perdí los estribos y le grité a mi compañero de cuarto.",
        ],
        "near": [
            "Me molestó que llegaran tarde pero lo hablamos tranquilos.",
            "Mi perro rompió un almohadón y me reí.",
            "Vi un partido muy caliente en la tele.",
            "Mi vecino se enojó con el encargado del edificio.",
        ],
    },
    "tecnica": {
        "conditions": [
            "Aplica herramientas de la terapia",
            "Usó una técnica aprendida en sesión",
            "Cuenta que practicó un ejercicio terapéutico",
            "Refiere haber puesto en práctica lo trabajado en terapia",
        ],
        "positive": [
            "Hice el ejercicio de respiración antes de la reunión y me calmé.",
            "Completé el registro de pensamientos que me diste.",
            "Usé la técnica de las cinco cosas que veo cuando me puse ansioso.",
            "Practiqué la relajación muscular antes de dormir.",
            "Cuestioné el pensamiento catastrófico como vimos en sesión.",
            "Apliqué lo de la exposición gradual y fui al banco solo.",
            "Escribí en el diario de emociones como acordamos.",
            "Hice la pausa de tres minutos cuando sentí que me enojaba.",
        ],
        "near": [
            "Vi un video de meditación pero no lo hice.",
            "Mi amiga hace yoga y dice que le sirve.",
            "Me compré un libro de autoayuda.",
            "No me acordé de hacer la tarea de la semana.",
        ],
    },
    "procrast": {
        "conditions": [
            "Procrastinación",
            "Posterga sus responsabilidades",
            "Refiere dejar las cosas para último momento",
            "Menciona no poder arrancar tareas pendientes",
        ],
        "positive": [
            "Tenía que mandar el trabajo práctico y lo dejé para mañana otra vez.",
            "Llevo días posponiendo la llamada al banco.",
            "Me pasé la tarde mirando videos en vez de estudiar.",
            "No arranco con la mudanza aunque es la semana que viene.",
            "Dejé todo para último momento y no llegué con la entrega.",
            "Hace un mes que tengo que ir al médico y lo voy pateando.",
            "Abrí el libro y lo cerré a los cinco minutos, no me pongo.",
            "Sigo postergando el informe que me pidió mi jefe.",
        ],
        "near": [
            "Terminé todas las tareas temprano y salí a pasear.",
            "Organicé la semana en una agenda nueva.",
            "Mi compañero siempre deja todo para último momento.",
            "Hoy fue un día productivo, tachué toda la lista.",
        ],
    },
    "plata": {
        "conditions": [
            "Problemas económicos",
            "Preocupación por deudas",
            "Menciona que no le alcanza el dinero",
            "Refiere angustia por la situación económica",
        ],
        "positive": [
            "Estoy hasta el cuello de deudas con la tarjeta.",
            "No me alcanza el sueldo ni para la comida.",
            "Me atrasé con las expensas y me llegó una intimación.",
            "Pedí plata prestada a mi hermano y me da vergüenza.",
            "Con lo que gano no llego al quince del mes.",
            "Me preocupa muchísimo cómo voy a pagar la cuota del auto.",
            "Me cortaron la luz por no pagar.",
            "Estoy angustiada porque perdí los ahorros.",
        ],
        "near": [
            "Me compré una campera en oferta.",
            "Cobré un bono en el trabajo y lo guardé.",
            "Mi amigo abrió una cuenta en el banco.",
            "Pagué todas las cuentas a término este mes.",
        ],
    },
    "redes": {
        "conditions": [
            "Uso excesivo del celular",
            "Pasa demasiado tiempo en redes sociales",
            "Refiere no poder dejar el teléfono",
            "Menciona uso compulsivo de redes",
        ],
        "positive": [
            "Estuve seis horas con el celular sin darme cuenta.",
            "No puedo dejar de mirar Instagram aunque me hace mal.",
            "Me despierto y lo primero que hago es agarrar el teléfono, y no lo suelto.",
            "Me pasé la noche viendo reels hasta que amaneció.",
            "Reviso las redes a cada rato, aunque esté comiendo.",
            "Siento ansiedad si no tengo el celular cerca.",
            "Me quedé enganchado con TikTok toda la tarde.",
            "Desinstalé Twitter y lo volví a instalar a la hora.",
        ],
        "near": [
            "Le mandé un audio a mi mamá por WhatsApp.",
            "Me compré un celular nuevo porque se me rompió el otro.",
            "Mi hermano trabaja de community manager.",
            "Usé el GPS del teléfono para llegar a la dirección.",
        ],
    },
}

# Everyday messages with no clinical content, written for training only.
NEUTRAL = [
    "Hoy arreglé la canilla de la cocina.",
    "Fui a la feria y compré frutas de estación.",
    "Vimos una película de animación con mis sobrinos.",
    "Estoy aprendiendo a tocar la guitarra.",
    "Mañana viene mi primo de visita.",
    "Cambié las cortinas del living.",
    "Me anoté en un curso de fotografía.",
    "Hoy fue un día soleado y caminé al trabajo.",
    "Llevé el perro al veterinario para las vacunas.",
    "Estuve haciendo empanadas con mi abuela.",
    "Se cortó internet un rato a la tarde.",
    "Compré semillas para la huerta.",
    "Mi equipo ganó el partido del domingo.",
    "Fuimos a una muestra de arte en el centro.",
    "Lavé la ropa y ordené la casa.",
    "Hoy estrené unas zapatillas.",
    "Estoy leyendo un libro de ciencia ficción.",
    "Hicimos un picnic en el parque.",
    "Arreglé la persiana del cuarto.",
    "Me tomé un café con medialunas en el bar de la esquina.",
    "Pasé por la librería y miré novedades.",
    "Llegó el invierno y saqué las frazadas.",
    "Estuve mirando recetas para el fin de semana.",
    "Hoy fue el último día del mes, nada especial.",
]


# Topic pairs whose messages can plausibly meet each other's conditions (a message about
# drinking to sleep meets a sleep condition). They are never paired as a negative, so the
# training labels stay clean; the eval set keeps such cases as explicitly labeled multi cases.
RELATED = {
    frozenset(pair)
    for pair in [
        ("alcohol", "sueno"), ("alcohol", "ex"), ("alcohol", "panico"), ("ira", "madre"),
        ("ira", "pareja"), ("ira", "trabajo"), ("redes", "procrast"), ("redes", "sueno"),
        ("examen", "panico"), ("examen", "procrast"), ("trabajo", "autocritica"),
        ("plata", "ex"), ("plata", "pareja"), ("atracon", "madre"), ("atracon", "pareja"),
        ("duelo", "madre"), ("aislamiento", "ex"), ("abandono", "autocritica"),
        ("atracon", "autocritica"), ("ex", "pareja"),
    ]
}


def unrelated(topic, topics):
    return [t for t in topics if t != topic and frozenset((topic, t)) not in RELATED]


def normalize(text):
    text = unicodedata.normalize("NFKD", text.lower())
    text = "".join(c for c in text if not unicodedata.combining(c))
    return " ".join("".join(c if c.isalnum() else " " for c in text).split())


def eval_messages():
    data = json.loads(EVAL_PATH.read_text(encoding="utf-8"))
    return {normalize(case["message"]) for case in data["cases"]}, data


def check_no_overlap(rows):
    """The training rows share no message with the eval set and no held-out topic condition."""
    eval_msgs, data = eval_messages()
    held_out = {data["conditions"][k]["text"] for k, v in data["conditions"].items() if v["held_out"]}
    leaked = [r["message"] for r in rows if normalize(r["message"]) in eval_msgs]
    if leaked:
        raise SystemExit("eval messages leaked into training: %r" % leaked[:5])
    leaked_conditions = [r["condition"] for r in rows if r["condition"] in held_out]
    if leaked_conditions:
        raise SystemExit("held-out conditions leaked into training: %r" % leaked_conditions[:5])
    eval_conditions = {v["text"] for v in data["conditions"].values()}
    reused = sorted({r["condition"] for r in rows if r["condition"] in eval_conditions})
    if reused:
        raise SystemExit("eval condition wording reused in training: %r" % reused)


def build_rows(seed=0, cross_per_positive=2, multi_count=300):
    rng = random.Random(seed)
    topics = sorted(TOPICS)
    rows = []

    def add(message, condition, label, kind):
        rows.append({"message": message, "condition": condition, "label": label, "kind": kind})

    for topic in topics:
        spec = TOPICS[topic]
        for msg in spec["positive"]:
            for cond in spec["conditions"]:
                add(msg, cond, 1, "positive")
            others = rng.sample(unrelated(topic, topics), cross_per_positive * 2)
            for other in others:
                add(msg, rng.choice(TOPICS[other]["conditions"]), 0, "cross_topic")
        for msg in spec["near"]:
            for cond in spec["conditions"]:
                add(msg, cond, 0, "near_miss")

    for msg in NEUTRAL:
        for other in rng.sample(topics, 3):
            add(msg, rng.choice(TOPICS[other]["conditions"]), 0, "neutral")

    for _ in range(multi_count):
        a, b = rng.sample(topics, 2)
        c = rng.choice([t for t in unrelated(a, topics) if t in unrelated(b, topics)])
        msg = rng.choice(TOPICS[a]["positive"]).rstrip(".") + ". " + rng.choice(TOPICS[b]["positive"])
        add(msg, rng.choice(TOPICS[a]["conditions"]), 1, "multi")
        add(msg, rng.choice(TOPICS[b]["conditions"]), 1, "multi")
        add(msg, rng.choice(TOPICS[c]["conditions"]), 0, "multi")

    # Deduplicate (message, condition) pairs, keeping the first label.
    seen, unique = set(), []
    for row in rows:
        key = (row["message"], row["condition"])
        if key not in seen:
            seen.add(key)
            unique.append(row)
    rng.shuffle(unique)
    return unique


def write_csv(rows, path):
    path.parent.mkdir(parents=True, exist_ok=True)
    with open(path, "w", encoding="utf-8", newline="") as handle:
        writer = csv.DictWriter(handle, fieldnames=["message", "condition", "label", "kind"])
        writer.writeheader()
        writer.writerows(rows)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--out", default=str(DATA_DIR / "trigger_train.csv"))
    parser.add_argument("--seed", type=int, default=0)
    args = parser.parse_args(argv)
    rows = build_rows(seed=args.seed)
    check_no_overlap(rows)
    write_csv(rows, Path(args.out))
    positives = sum(r["label"] for r in rows)
    print("wrote %d rows (%d positive, %d negative) to %s" % (len(rows), positives, len(rows) - positives, args.out))


if __name__ == "__main__":
    main()
