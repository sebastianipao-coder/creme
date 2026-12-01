# Creme

Gestione delle creme: produzione nel magazzino centrale, consegne ai punti vendita, conteggi e scarti.
Si apre da "Le mie app" (https://sebastianipao-coder.github.io/creme/) con lo stesso account.

## Chi fa cosa
- **Magazzino centrale** (persone con punto vendita "tutti" in Permessi): anagrafica creme, produzione (lotto e scadenza automatici),
  consegne ai punti vendita (escono prima i lotti che scadono prima), richieste da evadere, storni, scorte di tutti i punti.
- **Gestore di un punto vendita** (BO, EP, PE, RU, SB): vede solo il suo punto vendita, richiede creme al magazzino,
  a fine giornata fa il **conteggio** (l'app registra da sola quante ne sono state usate) e registra gli scarti.

## Regole
- Accesso: app `creme` in Permessi (`hub_puo('creme')`); punto vendita con `pv_ok(sede)`. Il magazzino centrale è `MC`.
- Niente sovrascritture: ogni operazione è un movimento nuovo in `creme_mov`; le giacenze (`creme_giacenze`) sono la somma.
  Un errore si corregge con uno **storno** (movimento opposto), non cancellando. Le creme si disattivano, non si cancellano.
- Anagrafica: si salvano solo i campi cambiati.

Database: `creme.sql` (già applicato al progetto Supabase "garage").
