// Werte aus Supabase → Project Settings → API eintragen.
// Der "anon public" Schlüssel ist öffentlich gedacht; die Daten schützen die Regeln in schema.sql.
window.SB_CONFIG = {
  url: "",              // z. B. https://abcdefgh.supabase.co
  anonKey: "",          // der lange "anon public" Schlüssel
  providers: []         // freigeschaltete Anmeldungen, z. B. ["google", "apple"]
};
