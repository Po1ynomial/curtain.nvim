#import "lib/notation.typ": velocity
#set page(width: 430pt, height: auto, margin: 12pt)
#set text(size: 18pt)
#show math.equation: set text(fill: rgb("#3065bf"))
#set math.equation(numbering: "(1)")

Given $velocity$, the first numbered equation is

$ E = m c^2 $ <energy>

#counter(math.equation).update(10)
#let radius = 4
#block[
  #let radius = 7
  #set math.equation(numbering: n => [Eq. #n])
  $ A = pi #radius^2 $
]

$ A = pi #radius^2 $

See @energy. The next formula has no number:

#set math.equation(numbering: none)
$ sum_(i=1)^n i^2 = (n(n+1)(2n+1))/6 $
