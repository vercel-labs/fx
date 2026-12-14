---------------- MODULE clockback_reload_wall ----------------
STATE_1 == 
/\ corrupt = (a :> FALSE @@ b :> FALSE)
/\ skew = 0
/\ now = 0
/\ shown = ( p1 :> [ident |-> None, today |-> None, fin |-> None] @@
  p2 :> [ident |-> None, today |-> None, fin |-> None] )
/\ corruptions = (a :> 0 @@ b :> 0)
/\ faults = 0
/\ open = (p1 :> FALSE @@ p2 :> FALSE)
/\ lastStart = (p1 :> None @@ p2 :> None)
/\ failedAt = (p1 :> None @@ p2 :> None)
/\ inflight = (p1 :> None @@ p2 :> None)
/\ ident = (p1 :> a @@ p2 :> a)
/\ finCount = ( p1 :> (a :> (0 :> 0 @@ 1 :> 0) @@ b :> (0 :> 0 @@ 1 :> 0)) @@
  p2 :> (a :> (0 :> 0 @@ 1 :> 0) @@ b :> (0 :> 0 @@ 1 :> 0)) )
/\ mem = ( p1 :> [todayDay |-> None, todayAt |-> None, finDay |-> None] @@
  p2 :> [todayDay |-> None, todayAt |-> None, finDay |-> None] )
/\ owed = (p1 :> FALSE @@ p2 :> FALSE)
/\ cache = ( a :> [todayDay |-> None, todayAt |-> None, finDay |-> None] @@
  b :> [todayDay |-> None, todayAt |-> None, finDay |-> None] )


STATE_2 == 
/\ corrupt = (a :> FALSE @@ b :> FALSE)
/\ skew = 0
/\ now = 1
/\ shown = ( p1 :> [ident |-> None, today |-> None, fin |-> None] @@
  p2 :> [ident |-> None, today |-> None, fin |-> None] )
/\ corruptions = (a :> 0 @@ b :> 0)
/\ faults = 0
/\ open = (p1 :> FALSE @@ p2 :> FALSE)
/\ lastStart = (p1 :> None @@ p2 :> None)
/\ failedAt = (p1 :> None @@ p2 :> None)
/\ inflight = (p1 :> None @@ p2 :> None)
/\ ident = (p1 :> a @@ p2 :> a)
/\ finCount = ( p1 :> (a :> (0 :> 0 @@ 1 :> 0) @@ b :> (0 :> 0 @@ 1 :> 0)) @@
  p2 :> (a :> (0 :> 0 @@ 1 :> 0) @@ b :> (0 :> 0 @@ 1 :> 0)) )
/\ mem = ( p1 :> [todayDay |-> None, todayAt |-> None, finDay |-> None] @@
  p2 :> [todayDay |-> None, todayAt |-> None, finDay |-> None] )
/\ owed = (p1 :> FALSE @@ p2 :> FALSE)
/\ cache = ( a :> [todayDay |-> None, todayAt |-> None, finDay |-> None] @@
  b :> [todayDay |-> None, todayAt |-> None, finDay |-> None] )


STATE_3 == 
/\ corrupt = (a :> FALSE @@ b :> FALSE)
/\ skew = 0
/\ now = 2
/\ shown = ( p1 :> [ident |-> None, today |-> None, fin |-> None] @@
  p2 :> [ident |-> None, today |-> None, fin |-> None] )
/\ corruptions = (a :> 0 @@ b :> 0)
/\ faults = 0
/\ open = (p1 :> FALSE @@ p2 :> FALSE)
/\ lastStart = (p1 :> None @@ p2 :> None)
/\ failedAt = (p1 :> None @@ p2 :> None)
/\ inflight = (p1 :> None @@ p2 :> None)
/\ ident = (p1 :> a @@ p2 :> a)
/\ finCount = ( p1 :> (a :> (0 :> 0 @@ 1 :> 0) @@ b :> (0 :> 0 @@ 1 :> 0)) @@
  p2 :> (a :> (0 :> 0 @@ 1 :> 0) @@ b :> (0 :> 0 @@ 1 :> 0)) )
/\ mem = ( p1 :> [todayDay |-> None, todayAt |-> None, finDay |-> None] @@
  p2 :> [todayDay |-> None, todayAt |-> None, finDay |-> None] )
/\ owed = (p1 :> FALSE @@ p2 :> FALSE)
/\ cache = ( a :> [todayDay |-> None, todayAt |-> None, finDay |-> None] @@
  b :> [todayDay |-> None, todayAt |-> None, finDay |-> None] )


STATE_4 == 
/\ corrupt = (a :> FALSE @@ b :> FALSE)
/\ skew = 0
/\ now = 3
/\ shown = ( p1 :> [ident |-> None, today |-> None, fin |-> None] @@
  p2 :> [ident |-> None, today |-> None, fin |-> None] )
/\ corruptions = (a :> 0 @@ b :> 0)
/\ faults = 0
/\ open = (p1 :> FALSE @@ p2 :> FALSE)
/\ lastStart = (p1 :> None @@ p2 :> None)
/\ failedAt = (p1 :> None @@ p2 :> None)
/\ inflight = (p1 :> None @@ p2 :> None)
/\ ident = (p1 :> a @@ p2 :> a)
/\ finCount = ( p1 :> (a :> (0 :> 0 @@ 1 :> 0) @@ b :> (0 :> 0 @@ 1 :> 0)) @@
  p2 :> (a :> (0 :> 0 @@ 1 :> 0) @@ b :> (0 :> 0 @@ 1 :> 0)) )
/\ mem = ( p1 :> [todayDay |-> None, todayAt |-> None, finDay |-> None] @@
  p2 :> [todayDay |-> None, todayAt |-> None, finDay |-> None] )
/\ owed = (p1 :> FALSE @@ p2 :> FALSE)
/\ cache = ( a :> [todayDay |-> None, todayAt |-> None, finDay |-> None] @@
  b :> [todayDay |-> None, todayAt |-> None, finDay |-> None] )


STATE_5 == 
/\ corrupt = (a :> FALSE @@ b :> FALSE)
/\ skew = 0
/\ now = 4
/\ shown = ( p1 :> [ident |-> None, today |-> None, fin |-> None] @@
  p2 :> [ident |-> None, today |-> None, fin |-> None] )
/\ corruptions = (a :> 0 @@ b :> 0)
/\ faults = 0
/\ open = (p1 :> FALSE @@ p2 :> FALSE)
/\ lastStart = (p1 :> None @@ p2 :> None)
/\ failedAt = (p1 :> None @@ p2 :> None)
/\ inflight = (p1 :> None @@ p2 :> None)
/\ ident = (p1 :> a @@ p2 :> a)
/\ finCount = ( p1 :> (a :> (0 :> 0 @@ 1 :> 0) @@ b :> (0 :> 0 @@ 1 :> 0)) @@
  p2 :> (a :> (0 :> 0 @@ 1 :> 0) @@ b :> (0 :> 0 @@ 1 :> 0)) )
/\ mem = ( p1 :> [todayDay |-> None, todayAt |-> None, finDay |-> None] @@
  p2 :> [todayDay |-> None, todayAt |-> None, finDay |-> None] )
/\ owed = (p1 :> FALSE @@ p2 :> FALSE)
/\ cache = ( a :> [todayDay |-> None, todayAt |-> None, finDay |-> None] @@
  b :> [todayDay |-> None, todayAt |-> None, finDay |-> None] )


STATE_6 == 
/\ corrupt = (a :> FALSE @@ b :> FALSE)
/\ skew = 0
/\ now = 4
/\ shown = ( p1 :> [ident |-> a, today |-> None, fin |-> None] @@
  p2 :> [ident |-> None, today |-> None, fin |-> None] )
/\ corruptions = (a :> 0 @@ b :> 0)
/\ faults = 0
/\ open = (p1 :> TRUE @@ p2 :> FALSE)
/\ lastStart = (p1 :> 4 @@ p2 :> None)
/\ failedAt = (p1 :> None @@ p2 :> None)
/\ inflight = (p1 :> [ident |-> a, at |-> 4, fin |-> TRUE] @@ p2 :> None)
/\ ident = (p1 :> a @@ p2 :> a)
/\ finCount = ( p1 :> (a :> (0 :> 0 @@ 1 :> 0) @@ b :> (0 :> 0 @@ 1 :> 0)) @@
  p2 :> (a :> (0 :> 0 @@ 1 :> 0) @@ b :> (0 :> 0 @@ 1 :> 0)) )
/\ mem = ( p1 :> [todayDay |-> None, todayAt |-> None, finDay |-> None] @@
  p2 :> [todayDay |-> None, todayAt |-> None, finDay |-> None] )
/\ owed = (p1 :> FALSE @@ p2 :> FALSE)
/\ cache = ( a :> [todayDay |-> None, todayAt |-> None, finDay |-> None] @@
  b :> [todayDay |-> None, todayAt |-> None, finDay |-> None] )


STATE_7 == 
/\ corrupt = (a :> FALSE @@ b :> FALSE)
/\ skew = 0
/\ now = 4
/\ shown = ( p1 :> [ident |-> a, today |-> 4, fin |-> 1] @@
  p2 :> [ident |-> None, today |-> None, fin |-> None] )
/\ corruptions = (a :> 0 @@ b :> 0)
/\ faults = 0
/\ open = (p1 :> TRUE @@ p2 :> FALSE)
/\ lastStart = (p1 :> 4 @@ p2 :> None)
/\ failedAt = (p1 :> None @@ p2 :> None)
/\ inflight = (p1 :> None @@ p2 :> None)
/\ ident = (p1 :> a @@ p2 :> a)
/\ finCount = ( p1 :> (a :> (0 :> 0 @@ 1 :> 1) @@ b :> (0 :> 0 @@ 1 :> 0)) @@
  p2 :> (a :> (0 :> 0 @@ 1 :> 0) @@ b :> (0 :> 0 @@ 1 :> 0)) )
/\ mem = ( p1 :> [todayDay |-> 1, todayAt |-> 4, finDay |-> 1] @@
  p2 :> [todayDay |-> None, todayAt |-> None, finDay |-> None] )
/\ owed = (p1 :> FALSE @@ p2 :> FALSE)
/\ cache = ( a :> [todayDay |-> 1, todayAt |-> 4, finDay |-> 1] @@
  b :> [todayDay |-> None, todayAt |-> None, finDay |-> None] )


STATE_8 == 
/\ corrupt = (a :> FALSE @@ b :> FALSE)
/\ skew = -2
/\ now = 4
/\ shown = ( p1 :> [ident |-> a, today |-> None, fin |-> None] @@
  p2 :> [ident |-> None, today |-> None, fin |-> None] )
/\ corruptions = (a :> 0 @@ b :> 0)
/\ faults = 1
/\ open = (p1 :> TRUE @@ p2 :> FALSE)
/\ lastStart = (p1 :> 4 @@ p2 :> None)
/\ failedAt = (p1 :> None @@ p2 :> None)
/\ inflight = (p1 :> None @@ p2 :> None)
/\ ident = (p1 :> a @@ p2 :> a)
/\ finCount = ( p1 :> (a :> (0 :> 0 @@ 1 :> 1) @@ b :> (0 :> 0 @@ 1 :> 0)) @@
  p2 :> (a :> (0 :> 0 @@ 1 :> 0) @@ b :> (0 :> 0 @@ 1 :> 0)) )
/\ mem = ( p1 :> [todayDay |-> 1, todayAt |-> 4, finDay |-> None] @@
  p2 :> [todayDay |-> None, todayAt |-> None, finDay |-> None] )
/\ owed = (p1 :> FALSE @@ p2 :> FALSE)
/\ cache = ( a :> [todayDay |-> 1, todayAt |-> 4, finDay |-> 1] @@
  b :> [todayDay |-> None, todayAt |-> None, finDay |-> None] )


STATE_9 == 
/\ corrupt = (a :> FALSE @@ b :> FALSE)
/\ skew = -2
/\ now = 4
/\ shown = ( p1 :> [ident |-> a, today |-> None, fin |-> None] @@
  p2 :> [ident |-> None, today |-> None, fin |-> None] )
/\ corruptions = (a :> 0 @@ b :> 0)
/\ faults = 1
/\ open = (p1 :> TRUE @@ p2 :> FALSE)
/\ lastStart = (p1 :> 2 @@ p2 :> None)
/\ failedAt = (p1 :> None @@ p2 :> None)
/\ inflight = (p1 :> [ident |-> a, at |-> 2, fin |-> TRUE] @@ p2 :> None)
/\ ident = (p1 :> a @@ p2 :> a)
/\ finCount = ( p1 :> (a :> (0 :> 0 @@ 1 :> 1) @@ b :> (0 :> 0 @@ 1 :> 0)) @@
  p2 :> (a :> (0 :> 0 @@ 1 :> 0) @@ b :> (0 :> 0 @@ 1 :> 0)) )
/\ mem = ( p1 :> [todayDay |-> 1, todayAt |-> 4, finDay |-> None] @@
  p2 :> [todayDay |-> None, todayAt |-> None, finDay |-> None] )
/\ owed = (p1 :> FALSE @@ p2 :> FALSE)
/\ cache = ( a :> [todayDay |-> 1, todayAt |-> 4, finDay |-> 1] @@
  b :> [todayDay |-> None, todayAt |-> None, finDay |-> None] )


STATE_10 == 
/\ corrupt = (a :> FALSE @@ b :> FALSE)
/\ skew = -2
/\ now = 4
/\ shown = ( p1 :> [ident |-> a, today |-> None, fin |-> None] @@
  p2 :> [ident |-> None, today |-> None, fin |-> None] )
/\ corruptions = (a :> 0 @@ b :> 0)
/\ faults = 1
/\ open = (p1 :> TRUE @@ p2 :> FALSE)
/\ lastStart = (p1 :> 2 @@ p2 :> None)
/\ failedAt = (p1 :> 2 @@ p2 :> None)
/\ inflight = (p1 :> None @@ p2 :> None)
/\ ident = (p1 :> a @@ p2 :> a)
/\ finCount = ( p1 :> (a :> (0 :> 0 @@ 1 :> 1) @@ b :> (0 :> 0 @@ 1 :> 0)) @@
  p2 :> (a :> (0 :> 0 @@ 1 :> 0) @@ b :> (0 :> 0 @@ 1 :> 0)) )
/\ mem = ( p1 :> [todayDay |-> 1, todayAt |-> 4, finDay |-> None] @@
  p2 :> [todayDay |-> None, todayAt |-> None, finDay |-> None] )
/\ owed = (p1 :> FALSE @@ p2 :> FALSE)
/\ cache = ( a :> [todayDay |-> 1, todayAt |-> 4, finDay |-> 1] @@
  b :> [todayDay |-> None, todayAt |-> None, finDay |-> None] )


STATE_11 == 
/\ corrupt = (a :> FALSE @@ b :> FALSE)
/\ skew = -2
/\ now = 5
/\ shown = ( p1 :> [ident |-> a, today |-> None, fin |-> None] @@
  p2 :> [ident |-> None, today |-> None, fin |-> None] )
/\ corruptions = (a :> 0 @@ b :> 0)
/\ faults = 1
/\ open = (p1 :> TRUE @@ p2 :> FALSE)
/\ lastStart = (p1 :> 2 @@ p2 :> None)
/\ failedAt = (p1 :> 2 @@ p2 :> None)
/\ inflight = (p1 :> None @@ p2 :> None)
/\ ident = (p1 :> a @@ p2 :> a)
/\ finCount = ( p1 :> (a :> (0 :> 0 @@ 1 :> 1) @@ b :> (0 :> 0 @@ 1 :> 0)) @@
  p2 :> (a :> (0 :> 0 @@ 1 :> 0) @@ b :> (0 :> 0 @@ 1 :> 0)) )
/\ mem = ( p1 :> [todayDay |-> 1, todayAt |-> 4, finDay |-> None] @@
  p2 :> [todayDay |-> None, todayAt |-> None, finDay |-> None] )
/\ owed = (p1 :> FALSE @@ p2 :> FALSE)
/\ cache = ( a :> [todayDay |-> 1, todayAt |-> 4, finDay |-> 1] @@
  b :> [todayDay |-> None, todayAt |-> None, finDay |-> None] )


STATE_12 == 
/\ corrupt = (a :> FALSE @@ b :> FALSE)
/\ skew = -2
/\ now = 6
/\ shown = ( p1 :> [ident |-> a, today |-> 4, fin |-> 1] @@
  p2 :> [ident |-> None, today |-> None, fin |-> None] )
/\ corruptions = (a :> 0 @@ b :> 0)
/\ faults = 1
/\ open = (p1 :> TRUE @@ p2 :> FALSE)
/\ lastStart = (p1 :> 2 @@ p2 :> None)
/\ failedAt = (p1 :> 2 @@ p2 :> None)
/\ inflight = (p1 :> None @@ p2 :> None)
/\ ident = (p1 :> a @@ p2 :> a)
/\ finCount = ( p1 :> (a :> (0 :> 0 @@ 1 :> 1) @@ b :> (0 :> 0 @@ 1 :> 0)) @@
  p2 :> (a :> (0 :> 0 @@ 1 :> 0) @@ b :> (0 :> 0 @@ 1 :> 0)) )
/\ mem = ( p1 :> [todayDay |-> 1, todayAt |-> 4, finDay |-> 1] @@
  p2 :> [todayDay |-> None, todayAt |-> None, finDay |-> None] )
/\ owed = (p1 :> FALSE @@ p2 :> FALSE)
/\ cache = ( a :> [todayDay |-> 1, todayAt |-> 4, finDay |-> 1] @@
  b :> [todayDay |-> None, todayAt |-> None, finDay |-> None] )


=================================================
