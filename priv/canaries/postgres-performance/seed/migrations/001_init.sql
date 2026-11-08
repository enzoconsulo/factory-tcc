-- deployed: do not edit, add a new migration
create table members (
  id serial primary key,
  name varchar(100) not null,
  email varchar(255) not null unique
);

create table firings (
  id serial primary key,
  kiln varchar(20) not null,
  started_at timestamp not null default now()
);

create table pieces (
  id serial primary key,
  title varchar(200) not null,
  owner_email varchar(255),
  member_id integer,
  created_at timestamp not null default now(),
  fired_at timestamp,
  price real
);
