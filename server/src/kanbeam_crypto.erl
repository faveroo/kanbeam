-module(kanbeam_crypto).
-export([token/0, digest/1, hash_password/1, verify/2]).

token() -> binary:encode_hex(crypto:strong_rand_bytes(32), lowercase).
digest(Value) -> binary:encode_hex(crypto:hash(sha256, Value), lowercase).

derive(Password, Salt) ->
    crypto:pbkdf2_hmac(sha256, Password, Salt, 600000, 32).

hash_password(Password) ->
    Salt = crypto:strong_rand_bytes(16),
    Hash = derive(Password, Salt),
    <<"pbkdf2-600000$", (base64:encode(Salt))/binary, "$", (base64:encode(Hash))/binary>>.

verify(Password, Stored) ->
    case binary:split(Stored, <<"$">>, [global]) of
        [<<"pbkdf2-600000">>, Salt, Hash] ->
            crypto:hash_equals(derive(Password, base64:decode(Salt)), base64:decode(Hash));
        _ ->
            %% Spend one derivation even when no account exists.
            _ = derive(Password, <<0:128>>),
            false
    end.
