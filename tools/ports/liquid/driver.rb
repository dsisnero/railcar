puts Liquid::Template.parse("Hello {{ name | upcase }}!").render({"name" => "Ada"})
