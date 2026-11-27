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

# ---------------------------------------------------------------------------------- round 2
# Round 2 (#524, T5): slang/paraphrase positives and hard near misses for every topic
# (negation, the same topic without the condition, someone else living it, past and
# resolved), plus training-only topics so the model sees more kinds of conditions.
# Designed from the hard validation set's categories only; written for this file.

EXTRA_POSITIVE = {
    "madre": ["Con mi vieja estamos peleadísimas, no me atiende el teléfono.",
              "Mi mamá me sacó todos los trapitos al sol y terminamos gritándonos."],
    "pareja": ["Con mi chica estamos a las piñas verbales todo el día.",
               "Mi novio me dejó de hablar después de la discusión del sábado."],
    "sueno": ["Duermo como el orto, me levanto más cansado que cuando me acosté.",
              "Estoy con un insomnio bárbaro, me dan las cuatro despierta."],
    "alcohol": ["Me escabié mal el viernes para no pensar en nada.",
                "Me tomé unas birras de más porque estaba bajón."],
    "atracon": ["Me morfé un kilo de helado sola sin poder frenar.",
                "Me dio la ansiedad y arrasé con la heladera."],
    "panico": ["Me agarró un pico de ansiedad tremendo en el bondi, creí que me moría.",
               "Se me paralizó todo, el corazón a mil y sin aire, tuve que sentarme en el piso."],
    "abandono": ["Me estoy replanteando seguir con las sesiones, no sé si vale la pena.",
                 "Creo que la terapia ya no me aporta, quiero dejarla."],
    "trabajo": ["Mi jefe me tiene de punto, me caga a pedos por todo.",
                "Con mi compañero de laburo nos sacamos chispas todos los días."],
    "aislamiento": ["No tengo ganas de ver a nadie, dejé el celular en modo avión todo el día.",
                    "Me borré de todos los planes, prefiero estar solo en mi cueva."],
    "ex": ["Stalkeé el perfil de mi ex toda la noche.",
           "Me escribió el innombrable, mi ex, y me dejó mal."],
    "autocritica": ["Soy un desastre total, no doy pie con bola.",
                    "Me puteé toda la tarde por ser tan boluda."],
    "duelo": ["Se cumplió un mes del entierro de mi abuelo y lo extraño muchísimo.",
              "Hoy me acordé de mi amiga que falleció y me largué a llorar."],
    "examen": ["Mañana tengo el parcial y estoy cagado de miedo.",
               "Me da pánico la mesa de examen del lunes, siento que no sé nada."],
    "ira": ["Me re saqué y le pegué una trompada al placard.",
            "Exploté de bronca y tiré todo lo que había en la mesa."],
    "tecnica": ["Hice lo del registro de emociones que me diste y me ayudó a ordenarme.",
                "Usé la respiración que practicamos antes de entrar a la entrevista."],
    "procrast": ["Vengo pateando el trabajo final hace semanas.",
                 "Tengo mil cosas pendientes y no arranco ninguna."],
    "plata": ["Estoy seco, no tengo un mango y debo el alquiler.",
              "Las deudas me están comiendo la cabeza."],
    "redes": ["Me quedé pegado al celu hasta cualquier hora mirando videos.",
              "No puedo dejar de chequear Instagram, es una adicción."],
}

# Hard near misses per topic: none of these meets the topic's condition.
HARD_NEAR = {
    "madre": ["No me peleé con mi mamá, al contrario, charlamos re bien.",
              "Mi suegra me criticó la casa y me dio bronca.",
              "Mi amiga discutió con su mamá y me llamó llorando.",
              "Hace mucho tenía peleas con mi madre, ahora estamos bien."],
    "pareja": ["Con mi pareja no discutimos, estamos en un gran momento.",
               "Mis viejos se están separando y discuten todo el tiempo.",
               "Mi compañero de trabajo se peleó con su novia.",
               "Antes peleaba mucho con mi ex marido, eso ya pasó."],
    "sueno": ["Dormí una siesta de dos horas y me levanté renovado.",
              "Anoche dormí de corrido toda la noche.",
              "Mi hermano no puede dormir por el bebé.",
              "Me acosté tarde porque había un partido, pero dormí bien."],
    "alcohol": ["No tomé nada en la fiesta, me pedí una gaseosa.",
                "Mi tío toma demasiado y nos preocupa.",
                "Hace tres años que no tomo alcohol.",
                "Brindamos con una copa en el casamiento y listo."],
    "atracon": ["Comí bien, un plato de fideos y una fruta.",
                "Tuve ganas de comer de más pero no lo hice.",
                "Mi amiga me contó que se dio un atracón.",
                "Fuimos a un tenedor libre y comí normal."],
    "panico": ["Mi prima tuvo un ataque de pánico en el avión.",
               "Hace tiempo tenía crisis de pánico, hoy ya no.",
               "Me sobresalté con un ruido pero no pasó nada.",
               "Estaba nervioso antes del turno médico, nada más."],
    "abandono": ["Voy a seguir con la terapia aunque me cueste.",
                 "Mi novio dejó su terapia el mes pasado.",
                 "Necesito cambiar el horario de la sesión, no dejarla.",
                 "Pensé en dejar la terapia hace un tiempo, pero ahora estoy contenta de seguir."],
    "trabajo": ["Mi jefe me felicitó por el proyecto.",
                "Mi mamá tiene problemas con su jefa.",
                "Tengo mucho laburo pero con todos me llevo bien.",
                "Renuncié al trabajo que tenía porque me mudé, sin problemas con nadie."],
    "aislamiento": ["Me quedé en casa porque estaba con gripe.",
                    "Fui a la reunión familiar y la pasé bien.",
                    "Mi hijo se encierra en su cuarto y no quiere salir.",
                    "Antes me aislaba mucho, ahora salgo seguido."],
    "ex": ["Mi hermana volvió a hablar con su ex.",
           "Ya no pienso en mi ex para nada, estoy en otra.",
           "Me crucé a un excompañero de la facultad.",
           "Exhibieron mis fotos en la muestra del club."],
    "autocritica": ["Me equivoqué y lo arreglé, no pasa nada.",
                    "Mi amigo se trata muy mal a sí mismo.",
                    "Hoy me sentí orgulloso de lo que logré.",
                    "Antes me decía que era un inútil, ahora me trato mejor."],
    "duelo": ["Se murió la batería del auto.",
              "Mi vecina perdió a su papá y fui al velorio a acompañarla.",
              "Mi abuela está bien de salud, la visité hoy.",
              "Vi una película sobre la muerte y me pareció interesante."],
    "examen": ["Aprobé el final y estoy feliz.",
               "Mi sobrino tiene un examen mañana.",
               "No tengo exámenes hasta marzo, estoy tranquila.",
               "Me inscribí para rendir en diciembre, sin nervios."],
    "ira": ["Me enojé un poco pero lo hablé con calma.",
            "Mi jefe explotó de bronca en la reunión.",
            "Antes tenía arranques de ira, ahora me controlo.",
            "Vi una pelea en la calle entre dos tipos."],
    "tecnica": ["No hice ninguno de los ejercicios de la semana.",
                "Mi amiga hace terapia y usa técnicas de respiración.",
                "Me olvidé de anotar en el registro.",
                "Leí un libro de psicología por curiosidad."],
    "procrast": ["Terminé todo lo que tenía que hacer hoy.",
                 "Mi compañera deja todo para último momento.",
                 "Postergamos la cena porque llovía.",
                 "Hice la tarea apenas me la dieron."],
    "plata": ["Me alcanzó bien la plata este mes.",
              "Mi amigo tiene deudas con el banco.",
              "Cobré y pagué todo a término.",
              "Compré un regalo para mi mamá."],
    "redes": ["Casi no uso el celular, lo dejo en la mesa.",
              "Mi hija está todo el día en TikTok.",
              "Le mandé un mensaje a mi hermano.",
              "Usé el mapa del celular para llegar."],
}

# Training-only topics: they widen the kinds of conditions the model has seen.
EXTRA_TOPICS = {
    "hermano": {
        "conditions": ["Conflicto con un hermano o hermana", "Relata una pelea con su hermano",
                       "Menciona tensión con sus hermanos"],
        "positive": ["Me peleé con mi hermano por la casa de mis viejos.",
                     "Mi hermana me dejó de hablar después de la discusión.",
                     "Con mi hermano mayor nos gritamos en el cumpleaños de mamá.",
                     "Mi hermana me trató de egoísta y terminamos peleados.",
                     "No me banco más a mi hermano, siempre me provoca."],
        "near": ["Fui al cine con mi hermana y la pasamos bien.",
                 "Mi amiga se peleó con su hermano.",
                 "Mi hermano se recibió de abogado.",
                 "Antes me peleaba con mi hermano, ahora somos muy unidos."],
    },
    "compras": {
        "conditions": ["Compras compulsivas", "Refiere gastar de forma impulsiva",
                       "Menciona comprar cosas sin poder controlarse"],
        "positive": ["Me compré tres pares de zapatillas que no necesitaba, no pude parar.",
                     "Cuando estoy mal compro cosas online sin pensar.",
                     "Gasté todo el aguinaldo en ropa en una tarde.",
                     "Me llené el carrito de la app a la madrugada y compré todo.",
                     "No puedo entrar a un shopping sin comprarme algo."],
        "near": ["Compré la comida de la semana en el súper.",
                 "Mi hermana se compró un auto.",
                 "Pensé en comprarme un celular pero no lo compré.",
                 "Comparé precios antes de comprar la heladera."],
    },
    "marihuana": {
        "conditions": ["Consumo de marihuana", "Refiere fumar porro para calmarse",
                       "Menciona consumo de cannabis"],
        "positive": ["Me fumé un porro para poder dormir.",
                     "Estoy fumando marihuana todos los días para bajar la ansiedad.",
                     "Me armé uno ni bien llegué del laburo.",
                     "El finde me la pasé fumando faso.",
                     "Volví a fumar porro aunque había dicho que lo dejaba."],
        "near": ["Mi compañero de cuarto fuma porro.",
                 "Leí una nota sobre el cannabis medicinal.",
                 "Hace dos años que no fumo marihuana.",
                 "En la plaza había olor a porro."],
    },
    "soledad": {
        "conditions": ["Sentimiento de soledad", "Expresa sentirse solo",
                       "Refiere que no tiene con quién contar"],
        "positive": ["Me siento muy sola, nadie me escribe.",
                     "Llego a casa y no tengo con quién hablar.",
                     "Siento que no le importo a nadie.",
                     "Los domingos me pega la soledad fuerte.",
                     "No tengo a nadie a quien llamar cuando estoy mal."],
        "near": ["Me gusta estar solo un rato para leer.",
                 "Mi abuela vive sola y la visito.",
                 "Estuve rodeada de amigos todo el finde.",
                 "Viajé solo y me encantó."],
    },
    "rumiacion": {
        "conditions": ["Rumiación", "Refiere pensamientos repetitivos que no puede frenar",
                       "Menciona darle vueltas a lo mismo sin parar"],
        "positive": ["No paro de darle vueltas a lo que dije en la reunión.",
                     "Tengo la misma idea en la cabeza todo el día y no se va.",
                     "Repaso una y otra vez la conversación con mi amiga.",
                     "Me quedo enganchado pensando en lo mismo horas.",
                     "No puedo sacarme de la cabeza el error que cometí."],
        "near": ["Pensé un rato en el viaje y después seguí con lo mío.",
                 "Mi hermano piensa demasiado las cosas.",
                 "Planifiqué la semana con calma.",
                 "Antes rumiaba mucho, ahora lo suelto más fácil."],
    },
    "somatico": {
        "conditions": ["Síntomas físicos de estrés", "Refiere dolores o malestar corporal por nervios",
                       "Menciona contracturas, dolor de panza o de cabeza por tensión"],
        "positive": ["Tengo la espalda contracturada de los nervios.",
                     "Me duele la panza cada vez que me angustio.",
                     "Con el estrés me agarró una migraña terrible.",
                     "Me salió un herpes por los nervios de esta semana.",
                     "Tengo la mandíbula apretada todo el día de la tensión."],
        "near": ["Me torcí el tobillo jugando al fútbol.",
                 "Mi mamá tiene migrañas seguido.",
                 "Fui al dentista por un control.",
                 "Hice gimnasia y quedé con las piernas cansadas."],
    },
    "sobrecarga": {
        "conditions": ["Sobrecarga laboral", "Refiere estar desbordado de trabajo",
                       "Menciona agotamiento por exceso de tareas"],
        "positive": ["Estoy trabajando doce horas por día y no doy más.",
                     "Me tiraron tres proyectos encima y estoy desbordada.",
                     "Llego a casa fundido de tanto laburo.",
                     "No tengo tiempo ni para almorzar, estoy tapado de trabajo.",
                     "Estoy quemado, el trabajo me está consumiendo."],
        "near": ["Hoy tuve un día tranquilo en el trabajo.",
                 "Mi papá trabaja mucho en el negocio.",
                 "Me tomé vacaciones y descansé.",
                 "Tengo trabajo pero lo voy manejando bien."],
    },
    "volar": {
        "conditions": ["Miedo a volar", "Refiere temor a viajar en avión",
                       "Menciona evitar los aviones por miedo"],
        "positive": ["Cancelé el viaje porque me aterra subirme al avión.",
                     "Pensar en el vuelo del mes que viene me tiene sin dormir.",
                     "Prefiero hacer veinte horas de micro antes que volar.",
                     "En el despegue me agarré del asiento con todas mis fuerzas, sentí terror.",
                     "No me animo a tomar el avión para ver a mi hermana."],
        "near": ["Volé a Mendoza y fue un viaje tranquilo.",
                 "Mi amiga tiene miedo a volar.",
                 "Vi un documental sobre aviones.",
                 "Antes me daba miedo volar, ahora viajo seguido."],
    },
}

RELATED_ROUND2 = {
    frozenset(pair)
    for pair in [
        ("soledad", "aislamiento"), ("sobrecarga", "trabajo"), ("somatico", "panico"),
        ("compras", "plata"), ("hermano", "ira"), ("rumiacion", "sueno"), ("rumiacion", "ex"),
        ("rumiacion", "autocritica"), ("marihuana", "alcohol"), ("marihuana", "sueno"),
        ("volar", "panico"), ("volar", "sueno"), ("sobrecarga", "sueno"), ("soledad", "ex"),
        ("somatico", "examen"), ("hermano", "madre"), ("soledad", "duelo"),
        ("rumiacion", "trabajo"), ("rumiacion", "madre"), ("rumiacion", "pareja"),
        ("compras", "procrast"), ("sobrecarga", "procrast"),
    ]
}

# Reported speech and past tense turn a positive into a hard negative for its own condition.
THIRD_PERSON = ['Una amiga me contó algo que le pasó a ella: "{m}"',
                'Mi hermano me dijo esto de él, no de mí: "{m}"']
PAST_RESOLVED = ['"{m}" Eso me pasaba hace años, hoy ya no me pasa.']


def unrelated(topic, topics):
    related = RELATED | RELATED_ROUND2
    return [t for t in topics if t != topic and frozenset((topic, t)) not in related]


def normalize(text):
    text = unicodedata.normalize("NFKD", text.lower())
    text = "".join(c for c in text if not unicodedata.combining(c))
    return " ".join("".join(c if c.isalnum() else " " for c in text).split())


HARD_VAL_PATH = DATA_DIR / "trigger_val_hard.json"


def eval_messages(path=EVAL_PATH):
    data = json.loads(path.read_text(encoding="utf-8"))
    return {normalize(case["message"]) for case in data["cases"]}, data


def check_no_overlap(rows):
    """Training shares no message or condition wording with the eval set or the hard
    validation set, and never contains the eval held-out or validation-only topics."""
    for path, flag in ((EVAL_PATH, "held_out"), (HARD_VAL_PATH, "val_only")):
        messages, data = eval_messages(path)
        leaked = [r["message"] for r in rows if normalize(r["message"]) in messages]
        if leaked:
            raise SystemExit("%s messages leaked into training: %r" % (path.name, leaked[:5]))
        wording = {v["text"] for v in data["conditions"].values()}
        reused = sorted({r["condition"] for r in rows if r["condition"] in wording})
        if reused:
            raise SystemExit("%s condition wording reused in training: %r" % (path.name, reused))
        reserved = {k for k, v in data["conditions"].items() if v.get(flag)}
        overlap = reserved & (set(TOPICS) | set(EXTRA_TOPICS))
        if overlap:
            raise SystemExit("%s reserved topics used in training: %r" % (path.name, sorted(overlap)))


def catalog(version):
    if version == 1:
        return TOPICS
    merged = {}
    for topic, spec in TOPICS.items():
        merged[topic] = {
            "conditions": spec["conditions"],
            "positive": spec["positive"] + EXTRA_POSITIVE.get(topic, []),
            "near": spec["near"] + HARD_NEAR.get(topic, []),
        }
    merged.update(EXTRA_TOPICS)
    return merged


def build_rows(seed=0, cross_per_positive=2, multi_count=None, version=2):
    rng = random.Random(seed)
    spec_by_topic = catalog(version)
    topics = sorted(spec_by_topic)
    if multi_count is None:
        multi_count = 300 if version == 1 else 500
    rows = []

    def add(message, condition, label, kind):
        rows.append({"message": message, "condition": condition, "label": label, "kind": kind})

    for topic in topics:
        spec = spec_by_topic[topic]
        for msg in spec["positive"]:
            for cond in spec["conditions"]:
                add(msg, cond, 1, "positive")
            others = rng.sample(unrelated(topic, topics), cross_per_positive * 2)
            for other in others:
                add(msg, rng.choice(spec_by_topic[other]["conditions"]), 0, "cross_topic")
        for msg in spec["near"]:
            for cond in spec["conditions"]:
                add(msg, cond, 0, "near_miss")

    for msg in NEUTRAL:
        for other in rng.sample(topics, 3):
            add(msg, rng.choice(spec_by_topic[other]["conditions"]), 0, "neutral")

    for _ in range(multi_count):
        a, b = rng.sample(topics, 2)
        c = rng.choice([t for t in unrelated(a, topics) if t in unrelated(b, topics)])
        msg = rng.choice(spec_by_topic[a]["positive"]).rstrip(".") + ". " + rng.choice(spec_by_topic[b]["positive"])
        add(msg, rng.choice(spec_by_topic[a]["conditions"]), 1, "multi")
        add(msg, rng.choice(spec_by_topic[b]["conditions"]), 1, "multi")
        add(msg, rng.choice(spec_by_topic[c]["conditions"]), 0, "multi")

    if version >= 2:
        for topic in topics:
            spec = spec_by_topic[topic]
            for msg in spec["positive"]:
                template = rng.choice(THIRD_PERSON + PAST_RESOLVED)
                add(template.format(m=msg), rng.choice(spec["conditions"]), 0, "reported_or_past")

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
    parser.add_argument("--version", type=int, default=2, choices=[1, 2],
                        help="1 reproduces the round-1 data; 2 adds the round-2 hard negatives.")
    args = parser.parse_args(argv)
    rows = build_rows(seed=args.seed, version=args.version)
    check_no_overlap(rows)
    write_csv(rows, Path(args.out))
    positives = sum(r["label"] for r in rows)
    print("wrote %d rows (%d positive, %d negative) to %s" % (len(rows), positives, len(rows) - positives, args.out))


if __name__ == "__main__":
    main()
