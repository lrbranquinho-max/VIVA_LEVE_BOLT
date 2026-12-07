-- Inativa por padrão. Ativar apenas junto com a publicação da pausa.
create schema if not exists private;
create table private.pausa_comercial (
  singleton boolean primary key default true check (singleton),
  ativa boolean not null default false
);
alter table private.pausa_comercial enable row level security;
revoke all on private.pausa_comercial from public, anon, authenticated, service_role;
insert into private.pausa_comercial default values;

create function private.verificar_pausa_comercial() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if (select ativa from private.pausa_comercial where singleton) then
    raise exception 'As vendas estão temporariamente suspensas.' using errcode = 'P0001';
  end if;
  return new;
end
$$;
revoke all on function private.verificar_pausa_comercial() from public, anon, authenticated;
create trigger pausa_pedidos before insert on public.pedidos
for each row execute function private.verificar_pausa_comercial();
create trigger pausa_kits before insert on public.planos_marmitas
for each row execute function private.verificar_pausa_comercial();
create trigger pausa_premium before insert on public.premium_checkouts
for each row execute function private.verificar_pausa_comercial();
