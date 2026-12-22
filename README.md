# Open Tether

Gratis tether-app til Mac via USB: live view, udløser og kameraindstillinger fra Mac'en, og billederne lander
direkte i en mappe. Lavet til Sony A7 II, men virker også med andre kameraer, som gphoto2 kender
(Canon, Nikon, Fuji, andre Sony). Appen er på dansk.

*Free USB tethering app for Mac (live view, shutter, camera settings, pictures straight to a folder). Made for the
Sony A7 II, works with most cameras supported by gphoto2. The interface is in Danish.*

## Download

Hent `Open-Tether.zip` under [Releases](https://github.com/jcskoedt/open-tether/releases), pak den ud, og flyt **Open Tether** til Programmer.

**Kræver** en Mac med Apple-chip (M1 eller nyere) og macOS 13 eller nyere. Der skal ikke installeres andet.

**Første gang** stopper macOS appen (se nedenfor hvorfor). Åbn den én gang, vælg **Færdig**
(på macOS 13 og 14: **OK** eller **Annuller**, ikke **Flyt til papirkurv**), gå til **Systemindstillinger > Anonymitet og sikkerhed**, og tryk **Åbn alligevel** ud for Open Tether.
Det skal kun gøres én gang.

Appen har ingen LUTs med. Under **Looks** vælger du din egen mappe med `.cube`-filer.

### Hvorfor advarer macOS?

Open Tether er gratis og er ikke godkendt af Apple. Den godkendelse koster et årligt gebyr, og uden den advarer macOS,
første gang appen åbnes. Advarslen siger ikke, at der er noget galt med appen, kun at Apple ikke har tjekket den.

Koden er åben. Alle kan læse, hvad appen gør, eller bygge den selv (se [For udvikling](#for-udvikling)).

Appen taler kun med kameraet over USB. Er **Søg automatisk efter nye versioner** slået til, spørger den også GitHub
én gang om dagen, hvad den nyeste version hedder. GitHub kan se din IP-adresse, ligesom når du besøger en hjemmeside, og hvilken
version af appen du har. Der sendes ikke andet: ingen konto, ingen statistik, intet om dine billeder eller dit kamera.
Den henter og installerer aldrig noget selv.

## Kom i gang

1. På kameraet: **Styr m. smartphone** = Fra, **USB-forbindelse** = Fjernbetjent pc (Sony). Andre mærker: sæt USB til PTP eller fjernstyring.
2. Luk andre tether-programmer (Tether Studio, Imaging Edge, EOS Utility, Lightroom-tether), tilslut kameraet med et datakabel, og tænd det.
3. Åbn **Open Tether**.

Billeder gemmes i `Billeder/Open Tether/<mappe>/`. Regn med, at kopien på Mac'en er den eneste:
det er ikke bekræftet, at A7 II også gemmer på kortet, når det styres fra Mac'en.
RAW og JPEG fra samme billede får samme navn, fx `OT_20261201-143012.arw` og `.jpg`. Billeder taget før navneskiftet hedder `A7_...` og vises som før.

Appen hed tidligere A7 Tether. Har du brugt den under det navn, følger dine indstillinger med første gang, du åbner Open Tether,
og den bliver ved med at bruge `Billeder/A7 Tether` og `Library/Application Support/A7 Tether`. Intet bliver flyttet eller slettet.

## Kamerasiden

| Område | Hvad |
|---|---|
| Live view | Starter selv og prøver igen, hvis kameraet ikke svarer. |
| Udløser | **Mellemrum**, knappen **Tag billede** eller udløseren på kameraet. Timer 3 eller 10 sek. |
| Kamera | ISO, lukkertid, blænde, eksponeringskompensation, hvidbalance, enkelt/serie. Menuerne viser kun det, kameraet og objektivet kan, og låses, når programhjulet styrer værdien. Objektivets grænser læses fra det nyeste billede. |
| Kameraets navn | Nederst til venstre. Klik for at se, hvad kameraet kan: live view, udløser, ISO, tid, blænde, hvidbalance og serie, og **Test kameraet igen**. Et nyt kamera testes selv første gang, og appen husker det i `~/Library/Application Support/Open Tether/Kameraer/`. |
| Stort billede | Skift mellem **Live view** og **Seneste billede** nederst, eller med **L**. Seneste billede følger med, hver gang du tager et nyt. |
| Lille live view | Når et billede vises stort, kører live view småt nederst i højre side. Slå det til og fra dér, eller klik på det for at gå til stort live view. |
| Looks | Knappen **Looks** viser det billede, du kigger på, med LUT'erne fra din egen LUT-mappe (.cube, undermapper bliver til grupper). Vælg mappen første gang; nye og slettede filer kommer med af sig selv. LUTs til log-video (S-Log, LogC ...) er skjult, til du slår **Vis log-LUTs** til. Hver LUT husker sin styrke. Klik for at vælge, justér styrken, og tryk **K** for at se originalen. Originalen ændres aldrig. **Gem med look** (Cmd-S) gemmer en JPEG-kopi i fuld størrelse i undermappen `Med look`. Kopierne ses under **Med look** i siden og i Alle billeder. |
| Zoom | I stor visning og i live view (dér 3×): dobbeltklik eller **Z** skifter mellem hele billedet og 100 %. Knib, **+** og **-**, eller Cmd + musehjul zoomer trinvist. Træk for at flytte. Zoomet bliver, når du bladrer. |
| Visning | Drej live view til lodret, gitter, og beskæring 1:1, 4:5, 9:16, 16:9. |
| Spøgelsesbillede | **Visning > Spøgelsesbillede** eller **G** lægger et svagt billede over live view, så næste produkt kan stå præcis som det forrige. Kilde: **Seneste billede** eller **Fast reference** (**Brug som reference** i stort billede og i Alle billeder; huskes, og findes filen ikke mere, bruges seneste billede). Styrke 10-80 % og **Forskel**, hvor det, der står ens, bliver sort. Følger drejning og zoom, ligger under gitter og beskæring og gemmes aldrig i filer. |
| Fokus-peaking | **Visning > Fokus-peaking** eller **P** farver de kanter, der står skarpt, i live view og i store billeder. Farve: Rød, Gul, Blå eller Hvid. Følsomhed: Lav, Mellem eller Høj. Huskes. Live view er kun 1024 pixel bredt, så tjek altid billedet ved 100 %, hvor hver pixel i filen bliver målt. Følger zoom og drejning, virker med spøgelsesbillede og looks, og gemmes aldrig i filer eller i klientvisningen. |
| Seneste | Nyeste billeder i højre side. Et RAW-billede vises, før hele filen er hentet. Klik for stort billede, ← → bladrer, Esc går tilbage. |
| Mappe | Øverst i højre side: omdøb, lav en ny, eller vælg en anden. En ny dag starter i en ny mappe med dagens dato. |
| Ny version | Er der en nyere version på GitHub, står det i en lille linje øverst i vinduet. **Gå til GitHub** åbner siden, hvor du selv henter den. **Ikke nu** skjuler den version. Appen spørger højst én gang om dagen. **Open Tether > Søg efter ny version…** spørger med det samme, og **Søg automatisk efter nye versioner** i samme menu slår det fra. |

## Klientvisning

**Klientvisning** (Cmd-Shift-K, menuen **Klientvisning** eller tv-knappen øverst) åbner et rent, sort vindue til kunden: uden knapper,
kun billedet. Det viser **Seneste billede** (standard), **Live view** eller **Følg hovedvinduet**. Nye billeder toner blødt ind.
Det aktive look vises på billederne, men kan slås fra under **Vis billeder med look**. Musen skjules efter 2 sek. uden bevægelse.
Alle valg ligger i menuen og i tv-knappens pil, aldrig på selve vinduet. Med flere skærme vælger du **Vis på <skærm>**, så fylder
vinduet hele den skærm. **Esc** går ud af fuld skærm. Forsvinder skærmen, flytter vinduet tilbage til Mac'ens egen skærm.

### Vis på tv med AirPlay

1. Åbn **Kontrolcenter > Skærmspejling**, og vælg dit Apple TV (eller et tv med AirPlay).
2. Vælg **Brug som separat skærm**.
3. Vælg **Klientvisning > Vis på <tv'ets navn>**.

Live view kommer lidt forsinket frem over AirPlay. Billederne er det, der fungerer bedst på tv'et.

## Alle billeder

Åbnes med **Se alle billeder**. Klik vælger, Cmd og Shift vælger flere, Cmd-A vælger alle. Dobbeltklik viser stort.
**U** eller stjernen stjernemarkerer.
Stjernemarkerede billeder lægges også i undermappen `Stjernemarkerede` i samme mappe. Originalen bliver, hvor den er,
og kopien fylder normalt ikke ekstra. Fjerner du stjernen, ryger kopien i papirkurven. **Slet** flytter til papirkurven og spørger altid først.

## For udvikling

- Bygning kræver kun Xcode Command Line Tools på en Mac med Apple-chip, ikke Homebrew. To trin:
  1. Én gang (ca. et minut): hent `Open-Tether-third-party-source.tar` under Releases, pak den ud, og kør `./build-deps.sh <mappen>`.
     Det bygger gphoto2, libgphoto2, libusb og resten fra kildekode til macOS 13 og nyere i mappen `deps/` (ikke i git). Det, der allerede er bygget, springes over.
  2. `./build.sh` bygger appen og lægger bibliotekerne fra `deps/` ind i den (`bundle-libs.sh`), så brugerens Mac ikke skal have andet.
- `dev/check-app.sh "Open Tether.app"` tjekker, at en færdig app kan køre alene på macOS 13 og nyere: versioner, stier, signatur, for nye funktioner og listen over kameraer.
- GitHub-workflowet **Older macOS** (`.github/workflows/older-macos.yml`) startes i hånden med en udgivelses tag og tester den færdige app på macOS 15 og 26.
- `xcrun swift dev/make-frames.swift dev/frames` tegner testbillederne til de falske kameraer igen. Appen har ingen LUTs med; testene laver deres egne.
- `dev/selftest.sh` bygger og tester alt mod et falsk kamera. `SELFTEST_APP=<sti til appen> dev/selftest.sh` tester en færdig app uden at bygge.
- `A7Tether.swift` kamera og kameraside, `PhotoStore.swift` mapper, `LibraryView.swift` alle billeder,
  `Looks.swift` LUTs, `ZoomView.swift` zoom, `CameraLimits.swift` hvad kamera og objektiv kan,
  `a7live.c` live view, udløser, overførsel og indstillinger direkte over USB. gphoto2 bruges kun ved start og til eksponeringskompensation.
  `ClientWindow.swift` klientvisning til tv eller anden skærm (test: `ClientSelfTest.swift`),
  `Rename.swift` overgangen fra det gamle navn A7 Tether: indstillinger kopieres én gang, gamle mapper bruges fortsat.
  `UpdateCheck.swift` søgning efter ny version (test: `UpdateSelfTest.swift`). Selvtestene spørger aldrig GitHub:
  `A7TETHER_UPDATE_URL=<fil eller URL>` peger søgningen et andet sted hen.
- Alle andre kameraer bruger `camlive.c` (libgphoto2), se `dev/camlive-protocol.md`. `CameraProfile.swift` kameraprofiler og Kamera-arket.
  `A7TETHER_FORCE_GENERIC=1` bruger camlive også til A7 II. `dev/fake-camlive.py` er et falsk Canon-kamera til testen.

## Licens

Open Tether's egen kode er under MIT-licensen (`LICENSE`). Appen indeholder gphoto2, libgphoto2, libusb og andre
open source-biblioteker under deres egne licenser (GPL og LGPL m.fl.). Se `THIRD_PARTY.md` for versioner.
Deres kildekode ligger ved siden af appen under Releases: `Open-Tether-third-party-source.tar`. Kun testet med Sony A7 II. Andre kameraer er testet med et simuleret kamera.
Med et rigtigt kamera er appen kun prøvet på macOS 27.
