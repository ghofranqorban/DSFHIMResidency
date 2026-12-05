-- Official (Mumaris) name on each resident. The short display name in "name" is untouched.
-- No ID number is stored. Empty = the portal falls back to the display name.
alter table residents add column if not exists official_name text;
