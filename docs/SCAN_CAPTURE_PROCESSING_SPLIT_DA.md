# Scan3D: to adskilte processer
Beslutning 10. december 2026. Krav fra fysisk iPhone-test: temperaturadvarsel efter ca. 5–10 sekunder efter objektlås, før første foto. Årsagen til varme er endnu ikke målt. Den første sikkerhedsrettelse er på PR #55.

## 1. Scanning – optag og gem
- Vælg eksplicit LiDAR, foto eller video; ingen automatisk parallel video i LiDAR/foto som standard.
- LiDAR-tilstand: ARKit-kamera og dybde/sporing er nødvendige; behold dem, men undgå live klassificeret mesh, Vision, tung 3D-visning og højopløsningsformat som standard, når disse ikke er nødvendige. Før ændring af ARKit-konfiguration skal dybdevalidering og koordinatsystem testes. Behold eksisterende avancerede mesh-funktion i en separat tilstand, indtil offline-erstatningen er verificeret.
- Gem dybdeprøver pr. vinkel, kameratransform (4×4), intrinsics, billedstørrelse, koordinatsystem-ID, tidsstempel, og farvefoto kun når valgt. Versionsmærket manifest og atomisk lagring; ingen overskrivning af originaler.
- Let kvalitetskontrol, vejledning og dækningsstatus under optagelse; begræns billedfrekvensen for egne analyser og UI-opdateringer. Ingen kø med ubegrænsede ARFrames.
- Valgfri kontinuerlig belysning kun ved utilstrækkeligt lys, hvis kamera/ARKit understøtter det. Sluk ved varme eller pause; LED bidrager selv til varme. Ekstern lampe foretrækkes.
- Ved alvorlig/kritisk iOS thermalState standses ARSession og video; gem færdige optagelser. Ingen omgåelse af iOS-beskyttelse eller automatisk genstart. Ved genstart: ny koordinatramme medmindre relokalisering er verificeret.
- Afslut scanning: vent på igangværende atomisk lagring, kontrollér manifest, luk ARSession og frigiv kamera/renderressourcer, vis status for gemte data.

## 2. Bearbejdning – fra gemte data, uden kamera
- Åbn et gemt projekt og validér dataintegritet, koordinatramme og tilstrækkelig dækning.
- Sammenfør gemte dybdeprøver én gang, filtrér usikre målinger, rekonstruér mesh fra offline-data, og kontrollér huller/overflader. Skeln målt og beregnet geometri. Eksport PLY/OBJ; STL først efter printbarhedskontrol.
- Beregninger i afgrænsede arbejdsenheder med checkpoints, annullering og termisk pause. Ingen ARSession, video eller Vision-kamerastream i denne fase. Ingen blanding af uregistreret geometri fra forskellige koordinatsystemer.
- Den eksisterende OBJ-eksport afhænger af ARKit currentFrame/mesh anchors. Den kan ikke bare flyttes efter stop(); offline mesh eller en serialiseret mesh-snapshot skal implementeres og verificeres før eksisterende funktion fjernes.
- Den eksisterende foto-pipeline genopbygger samlet punktsky for hvert foto; erstat det med per-vinkel lagring og en afsluttende samling. Migrér gemte projekter uden datatab og med kompatibilitet.

## Test- og udgivelsesport
1. CI: native build + eksisterende test; nye tests af faseovergange, gemning/afbrydelse, termisk politik og offline-behandling uden ARSession.
2. Fysisk, afkølet iPhone 14 Pro Max: log iOS thermalState, tid til første godkendte capture, frame-tid, batteriforbrug, antal gemte vinkler. Først 1 foto, derefter 1 minut og længere kun hvis temperaturen tillader det. Stop ved varmeadvarsel. Ingen påstået bestemt temperatur i grader fra thermalState.
3. Sammenlign med tidligere build under ens forhold; med og uden video, højopløsning og live mesh, én variabel ad gangen. Ingen lovet forbedringsprocent uden målinger.
4. Kontrollér at kamera og LiDAR er frigivet før offline-bearbejdning; genåbn projekt, kontrollér eksport og originaler. Først derefter signeret installation og frigivelse.

## Fælles AI-designregel
AI skal vælge én ressourcekrævende hovedopgave ad gangen, planlægge datalagring før behandling, måle ressourceforbrug, bevare checkpoints og automatisk foreslå lettere arbejdsgange. Kan genbruges i Invent Lab AI og andre projekter; dette dokument implementerer ikke deres kode.

Status: arkitekturkrav, ikke implementeret i fuld længde. Første termiske hotfix er separat kodeændring på samme PR.
