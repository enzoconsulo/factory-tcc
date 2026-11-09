-- deployed: do not edit, add a new migration
create table stalls (
  id serial primary key,
  code varchar(12) not null unique,
  name varchar(100) not null,
  owner_email varchar(255)
);

create table receipts (
  id serial primary key,
  stall_code varchar(12),
  stall_id integer,
  status varchar(10) not null default 'open',
  issued_at timestamp not null default now(),
  total real
);
