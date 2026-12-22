import { atlas } from './atlas';

export function paused() {
  // O middleware Edge pode não receber o .env.production em tempo de execução.
  // Só liberar vendas em builds de produção com desativação explícita.
  return process.env.MAINTENANCE_MODE === 'true' ||
    (process.env.NODE_ENV === 'production' && process.env.MAINTENANCE_MODE !== 'false');
}

export function unavailable() {
  return new Response(JSON.stringify({ error: 'As vendas estão temporariamente suspensas.' }), {
    status: 503,
    headers: { 'Content-Type': 'application/json; charset=utf-8', 'Cache-Control': 'no-store' },
  });
}

export const pausePage = `<!doctype html>
<html lang="pt-BR"><head>
<meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>Viva Leve — Loja em pausa</title>
<style>
*{box-sizing:border-box}body{margin:0;display:grid;place-items:center;min-height:100vh;min-height:100svh;padding:20px;color:#302740;background:radial-gradient(ellipse at top left,#e6fae9,transparent 56%),radial-gradient(ellipse at bottom right,#e9ddff,transparent 56%),#faf9fd;font:1.1rem/1.6 system-ui,sans-serif}
main{width:min(100%,640px);padding:clamp(26px,6vw,64px);text-align:center;border-radius:32px;background:white;box-shadow:0 18px 64px #49237610}
svg{width:min(245px,100%)}h1{font-size:clamp(1.85rem,5vw,2.7rem);line-height:1.1;letter-spacing:-.045em;color:#4c1d95;margin:24px 0}
p{max-width:30em;margin:16px auto}strong{display:block;color:#047857;margin-top:32px}strong:before{content:"";display:block;width:46px;height:4px;border-radius:5px;background:#baf328;margin:0 auto 20px}
nav{display:flex;flex-wrap:wrap;gap:12px;margin-top:18px}
nav a{flex:1 1 155px;padding:13px 16px;border-radius:16px;font-weight:750;text-decoration:none;color:white;background:#4c1d95}
nav a:nth-child(2){background:#baf328;color:#391571}
nav a:last-child{flex-basis:100%;background:#047857}
nav a:focus-visible{outline:3px solid #047857;outline-offset:4px}
</style></head><body><main>
<svg viewBox="0 0 400 130" role="img" aria-label="Viva Leve">
<defs><linearGradient id="v" x2="1" y2="1"><stop stop-color="#7c3aed"/><stop offset="1" stop-color="#4c1d95"/></linearGradient><linearGradient id="l" x2="1" y2="1"><stop stop-color="#10b981"/><stop offset="1" stop-color="#047857"/></linearGradient></defs>
<g transform="translate(20 20)" stroke-linecap="round" stroke-linejoin="round" stroke-width="14" fill="none"><path d="M10 10L40 80L70 10" stroke="url(#v)"/><path d="M70 10V80H110" stroke="url(#l)"/><path d="M110 80C125 80 130 65 120 55C110 45 95 50 95 65" fill="url(#l)"/></g>
<text x="170" y="75" font-size="46" font-weight="900" fill="#4c1d95" letter-spacing="-1">VIVA<tspan fill="#10b981">LEVE</tspan></text>
<text x="172" y="102" font-size="13" font-weight="700" fill="#64748b" letter-spacing="3.5">SAÚDE E PRATICIDADE</text></svg>
<h1>Nossa loja está em pausa</h1>
<p>Os pedidos e pagamentos estão temporariamente suspensos.</p>
<p>Agradecemos a todos os clientes que fizeram parte da nossa trajetória e esperamos estar de volta em breve.</p>
<strong>Dieta e Treino continuam gratuitos.</strong>
<nav aria-label="Recursos gratuitos">
  <a href="/dieta">Minha dieta</a>
  <a href="/meu-treino">Meu treino</a>
  <a href="${atlas.href}" rel="noreferrer">${atlas.label}</a>
</nav>
<p>Equipe Viva Leve</p></main></body></html>`;
