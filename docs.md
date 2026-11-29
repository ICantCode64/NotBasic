# NotBasic - Docs
Lets start with the basics, you can declare a variable using 
```
Variable something = 'Hi'
```
Then you can call commands/functions using:
``YourFunction()`` - For user functions and
``Print 'Hi!'`` - For commands

## Syntax
Syntax is easy. Done. Its very easy.

## Loops
There are loops yes
here are some examples.

```
While true
    Print 'hi'
End
```
```
For i = 0 To 10
    Print i
End
```

## Conditions
Yes, some examples:
```
If 1+1 == 2
    Print 'Yay'
End
```
```
If 1+2 == 2
    Print 'Yay'
Else
    Print 'Not yay!'
End
```
```
If 1+2 == 2
    Print 'Yay'
ElseIf 1+3 == 4
    Print 'Yay 2'
Else
    Print 'Not yay!'
End
```

## Functions
Yes.
```
Function myfunction(arg1, arg2)
    Return arg1 + arg2
End

Print myfunction(1, 1)
```

## Return&Type Checks.
So you can check return types and values using these thingies:
```
Function myfunction(arg1, arg2)
    Return arg1 + arg2
End

Print <<int>>myfunction(1,1) // This one checks types, it works
Print <<float>>myfunction(1,1) // This one also checks types but errors
```
```
Function myfunction(arg1, arg2)
    Return arg1 + arg2
End

Print <2>myfunction(1,1) // This one checks the return value, it works
Print <3>myfunction(1,1) // Same thing but crashes
```

## Commands
Ok look, im too lazy just check NotBasic.lua Language variable.