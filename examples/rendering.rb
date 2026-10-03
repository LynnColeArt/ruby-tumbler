# frozen_string_literal: true

# Inputs are HTML fragments escaped by the caller. This is output assembly,
# not an HTML escaping API or a complete Rails view renderer.
def render_card(title_html, body_html, footer_html)
  '<article class="card"><h2>' + title_html + '</h2><div class="body">' + body_html + '</div><footer>' + footer_html + '</footer></article>'
end

def interpolate_card(title_html, body_html, footer_html)
  "<article class=\"card\"><h2>#{title_html}</h2><div class=\"body\">#{body_html}</div><footer>#{footer_html}</footer></article>"
end
