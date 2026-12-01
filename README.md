# Creme

Creme per le pizze: prodotte nel laboratorio centrale in sacchetti sotto vuoto (bi-porzione),
consegnate una volta a settimana ai punti vendita in base ai consumi.
Si apre da "Le mie app" (https://sebastianipao-coder.github.io/creme/) con lo stesso account.

## Come funziona
- **Check della domenica** (punto vendita): per ogni crema i sacchetti chiusi rimasti e quelli buttati in settimana.
  L'app registra gli scarti e calcola da sola quanti ne sono stati usati.
- **Consumi**: per ogni punto vendita e crema, sacchetti usati a settimana (lunedì-domenica) e media delle ultime 4 settimane con check.
- **Da produrre** (laboratorio): per ogni crema
  consumo medio dei punti vendita + margine della crema − sacchetti ancora buoni nei punti vendita
  + scorta minima del magazzino − sacchetti buoni in magazzino. Con il totale degli ingredienti dalle ricette.
  "Registra la produzione" crea un lotto per crema con la sua scadenza.
- **Consegna**: *settimanale* (quantità proposte per il punto vendita: media + margine − quelle che ha) oppure
  *extra* (ordini fatti dal gestionale, quantità scritte a mano). Escono per primi i lotti che scadono prima.
- **Creme**: durata, margine %, scorta minima, porzioni e ricetta per 1 sacchetto.

## Chi fa cosa
- Magazzino centrale / laboratorio (persone con "tutti i punti vendita" in Permessi): tutto.
- Gestore di un punto vendita (BO, EP, PE, RU, SB): vede solo il suo, fa il check e registra gli scarti.

## Regole
- Accesso: app `creme` in Permessi (`hub_puo('creme')`); punto vendita con `pv_ok(sede)`. Il magazzino centrale è `MC`.
- Niente sovrascritture: ogni operazione è un movimento nuovo in `creme_mov`; le giacenze sono la somma.
  Un errore si corregge con uno storno. Ogni check è un record nuovo (vale l'ultimo della settimana).
- Anagrafica e ricette: si salvano solo i campi cambiati.

Database: `creme.sql` e `creme_v2.sql` (già applicati al progetto Supabase "garage").
