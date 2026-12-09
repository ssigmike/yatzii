// Yatzii – beállítások. Ezeket a README 2. és 6. lépése alapján töltsd ki.
// A Supabase "anon"/"publishable" kulcs nyilvános kulcs, nyugodtan mehet GitHubra
// (az adatokat a schema.sql jogosultságai védik). A SERVICE ROLE kulcsot SOHA ne írd ide!
window.YZ_CONFIG = {
  supabaseUrl: 'https://pkmcymphnanoqqueprrw.supabase.co/rest/v1/',      // pl. 'https://abcdefghijkl.supabase.co'
  supabaseAnonKey: 'sb_publishable_D8Lm38ATEHeDIUAqi_horQ_Gw8lEx3t',  // Project Settings → API Keys → anon / publishable kulcs
  vapidPublicKey: ''    // tools/vapid.html által generált PUBLIC kulcs (értesítésekhez)
};
