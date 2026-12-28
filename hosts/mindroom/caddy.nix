{ config, ... }:
let
  constants = import ./constants.nix;
  inherit (constants)
    publicChatDomain
    publicSiteDomain
    ;
  inherit (config.mindroom.runtime) lab chat;

  # Sign-in codes can reach queries and redirect or referrer headers on either domain.
  redactSignIn = ''
    format filter {
      wrap json
      fields {
        request>uri regexp "[?].*$" ""
        request>headers>Referer delete
        resp_headers>Location delete
      }
    }
  '';
  accessLog = host: ''
    output file ${config.services.caddy.logDir}/access-${host}.log
    ${redactSignIn}
  '';
in
{
  services.caddy = {
    enable = true;
    logFormat = ''
      level ERROR
      ${redactSignIn}
    '';
    virtualHosts = {
      # All virtual hosts bind :80 on purpose: in the reference setup an
      # external reverse proxy (Traefik) terminates TLS for the public
      # hostnames and forwards plain HTTP to this container. If you have no
      # such proxy, drop the ":80" suffixes so Caddy provisions certificates
      # itself (requires public DNS + reachability on 80/443).
      "${publicSiteDomain}:80" = {
        logFormat = accessLog "${publicSiteDomain}:80";
        extraConfig = ''
          route {
            # Served even though federation is disabled in Tuwunel; harmless,
            # and correct if federation is ever turned on.
            handle /.well-known/matrix/server {
              header Content-Type application/json
              respond 200 {
                body "{\"m.server\":\"${publicSiteDomain}:443\"}"
                close
              }
            }

            handle /.well-known/matrix/client {
              header Content-Type application/json
              header Access-Control-Allow-Origin *
              respond 200 {
                body "{\"m.homeserver\":{\"base_url\":\"https://${publicSiteDomain}\"}}"
                close
              }
            }

            @homeserver path /_matrix/* /_tuwunel/* /.well-known/openid-configuration
            handle @homeserver {
              reverse_proxy 127.0.0.1:8008
            }

            handle /.well-known/matrix/* {
              respond "Not found" 404
            }

            ${
              if chat.enable then
                ''
                  # The hosted-runtime backend (mindroom-chat) serves the app
                  # and the /v1/local-mindroom API on 8766.
                  handle {
                    reverse_proxy 127.0.0.1:8766
                  }
                ''
              else
                ''
                  ${
                    if lab.enable then
                      ''
                        # Use the decoded, uncleaned path (unlike Caddy's path matcher).
                        # Do not let ambiguous paths into the no-key lab API.
                        @connections {
                          vars_regexp {http.request.uri.path} ^/(api/)?connections(/.*)?$
                          not vars_regexp {http.request.uri.path} `//|/\.{1,2}(/|$)|\\|%[0-9A-Fa-f]{2}`
                        }
                        handle @connections {
                          reverse_proxy 127.0.0.1:8765
                        }

                        # The callback requires pending OAuth state; success only renders a notice.
                        @oauth_return {
                          method GET
                          vars_regexp {http.request.uri.path} ^/api/oauth/[a-zA-Z0-9:_-]+/(callback|success)$
                        }
                        handle @oauth_return {
                          reverse_proxy 127.0.0.1:8765
                        }

                        # Open dashboard OAuth pages on the browser's local tunnel, never through Caddy.
                        @oauth_loopback {
                          method GET HEAD
                          vars_regexp {http.request.uri.path} ^/api/oauth/[a-zA-Z0-9:_-]+/(authorize|reset)$
                        }
                        handle @oauth_loopback {
                          header Cache-Control "no-store"
                          header Referrer-Policy "no-referrer"
                          redir http://localhost:8765{uri} 302
                        }
                      ''
                    else
                      ""
                  }
                  # Never proxy the no-key lab dashboard or its other APIs.
                  handle {
                    respond "Not found" 404
                  }
                ''
            }
          }
        '';
      };

      "${publicChatDomain}:80" = {
        logFormat = accessLog "${publicChatDomain}:80";
        extraConfig = ''
          reverse_proxy 127.0.0.1:8090
        '';
      };
    };
  };
}
